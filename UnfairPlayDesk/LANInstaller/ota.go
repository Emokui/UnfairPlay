package main

import (
	"archive/zip"
	"errors"
	"io"
	"strings"

	"howett.net/plist"
)

type metadata struct{ ID, Version, Title string }

var unsuitable = errors.New("未识别到完整的 iPhone 应用信息或签名资源，请检查所选 IPA。")

func readPart(file *zip.File) ([]byte, error) {
	const limit = 2 << 20
	if file == nil || !file.Mode().IsRegular() || file.UncompressedSize64 > limit {
		return nil, unsuitable
	}
	in, err := file.Open()
	if err != nil {
		return nil, unsuitable
	}
	defer in.Close()
	data, err := io.ReadAll(io.LimitReader(in, limit+1))
	if err != nil || len(data) > limit {
		return nil, unsuitable
	}
	return data, nil
}
func value(dict map[string]any, k string) string {
	v, _ := dict[k].(string)
	return strings.TrimSpace(v)
}

// Return only a classification to the UI. Neither the address nor the plist
// belongs in the subprocess output, logs, or manifest request.
func accountNotice(f io.ReaderAt, size int64) (notice string) {
	defer func() {
		if recover() != nil {
			notice = "unknown"
		}
	}()
	archive, err := zip.NewReader(f, size)
	if err != nil {
		return "unknown"
	}
	seen := false
	for _, entry := range archive.File {
		if !strings.EqualFold(strings.TrimPrefix(entry.Name, "./"), "iTunesMetadata.plist") {
			continue
		}
		if seen {
			return "unknown"
		}
		seen = true
		data, err := readPart(entry)
		if err != nil {
			return "unknown"
		}
		var fields map[string]any
		if _, err := plist.Unmarshal(data, &fields); err != nil || fields == nil {
			return "unknown"
		}
		risk := classifyAccountFields(fields)
		if risk != "" {
			return risk
		}
	}
	return ""
}

// A file that exceeds the inspection budget requires the same confirmation as
// unreadable metadata. No field values are copied into the service response.
func classifyAccountFields(fields map[string]any) string {
	remaining := 8192
	var walk func(any, int) string
	walk = func(value any, depth int) string {
		remaining--
		if remaining < 0 || depth > 24 {
			return "unknown"
		}
		risk := ""
		switch node := value.(type) {
		case map[string]any:
			for key, child := range node {
				norm := canonicalAccountKey(key)
				if isKnownAccountFieldKey(norm) && hasNonEmptyMetadataValue(child) {
					return "present"
				}
				childRisk := walk(child, depth+1)
				if childRisk == "present" {
					return "present"
				}
				if childRisk == "" && isAccountContainerKey(norm) && hasNonEmptyMetadataValue(child) {
					childRisk = "unknown"
				}
				risk = mergePrivacyRisk(risk, childRisk)
			}
		case []any:
			for _, child := range node {
				childRisk := walk(child, depth+1)
				if childRisk == "present" {
					return "present"
				}
				risk = mergePrivacyRisk(risk, childRisk)
			}
		}
		return risk
	}
	return walk(fields, 0)
}

func canonicalAccountKey(key string) string {
	var b strings.Builder
	for _, r := range strings.TrimSpace(key) {
		switch r {
		case ' ', '\t', '\n', '\r', '-', '_', '.':
			continue
		default:
			if r >= 'A' && r <= 'Z' {
				r += 'a' - 'A'
			}
			b.WriteRune(r)
		}
	}
	return b.String()
}

func isKnownAccountFieldKey(norm string) bool {
	switch norm {
	case "appleid", "appleidemail", "appleaccount",
		"username", "accountname", "accountid",
		"email", "emailaddress", "useremail", "accountemail", "owneremail", "purchaseremail",
		"purchaserid", "purchasername", "buyerid", "buyername",
		"ownerid", "ownername", "downloaderid", "downloadername",
		"dsid", "dspersonid", "altdsid", "alternatedsid", "personid", "userid",
		"paidaccount", "familyid":
		return true
	default:
		return false
	}
}

func isAccountContainerKey(norm string) bool {
	switch norm {
	case "accountinfo", "account", "accounts",
		"userinfo", "purchaser", "purchaserinfo",
		"ownerinfo", "buyerinfo", "familyinfo",
		"appleaccountinfo", "storeaccount", "downloadaccount":
		return true
	default:
		return strings.HasPrefix(norm, "accountinfo") || strings.HasSuffix(norm, "accountinfo")
	}
}

func hasNonEmptyMetadataValue(value any) bool {
	switch v := value.(type) {
	case nil:
		return false
	case string:
		return strings.TrimSpace(v) != ""
	case []byte:
		return len(v) > 0
	case map[string]any:
		for _, child := range v {
			if hasNonEmptyMetadataValue(child) {
				return true
			}
		}
		return false
	case []any:
		for _, child := range v {
			if hasNonEmptyMetadataValue(child) {
				return true
			}
		}
		return false
	default:
		return true
	}
}

func mergePrivacyRisk(a, b string) string {
	if a == "present" || b == "present" {
		return "present"
	}
	if a == "unknown" || b == "unknown" {
		return "unknown"
	}
	return ""
}

// Quick mode only reads the app's public metadata. Signature validity,
// account authorization and device eligibility are determined by iOS.
func inspectPackage(f io.ReaderAt, size int64) (m *metadata, err error) {
	defer func() {
		if recover() != nil {
			m = nil
			err = unsuitable
		}
	}()
	archive, err := zip.NewReader(f, size)
	if err != nil {
		return nil, unsuitable
	}
	var root string
	parts := map[string]*zip.File{}
	for _, part := range archive.File {
		fields := strings.SplitN(part.Name, "/", 3)
		if len(fields) != 3 || fields[0] != "Payload" || !strings.HasSuffix(fields[1], ".app") {
			continue
		}
		k := fields[2]
		if k != "Info.plist" && k != "_CodeSignature/CodeResources" {
			continue
		}
		if (root != "" && root != fields[1]) || parts[k] != nil {
			return nil, unsuitable
		}
		root = fields[1]
		parts[k] = part
	}
	if sig := parts["_CodeSignature/CodeResources"]; sig == nil || !sig.Mode().IsRegular() || sig.UncompressedSize64 == 0 {
		return nil, unsuitable
	}
	data, err := readPart(parts["Info.plist"])
	if err != nil {
		return nil, err
	}
	var info map[string]any
	if _, err = plist.Unmarshal(data, &info); err != nil {
		return nil, unsuitable
	}
	id, version, title := value(info, "CFBundleIdentifier"), value(info, "CFBundleVersion"), value(info, "CFBundleDisplayName")
	if id == "" || version == "" {
		return nil, unsuitable
	}
	if title == "" {
		title = value(info, "CFBundleName")
	}
	if title == "" {
		title = id
	}
	if len(id) > 255 || strings.Trim(id, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-") != "" ||
		len(version) > 64 || len(title) > 256 || strings.ContainsAny(version+title, "\r\n\x00") ||
		value(info, "CFBundlePackageType") != "APPL" || value(info, "CFBundleExecutable") == "" {
		return nil, unsuitable
	}
	if platform := value(info, "DTPlatformName"); platform != "" && platform != "iphoneos" {
		return nil, unsuitable
	}
	return &metadata{id, version, title}, nil
}
