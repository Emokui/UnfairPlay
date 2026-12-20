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
