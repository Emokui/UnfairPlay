package fairplay

import (
	"archive/zip"
	"bytes"
	"crypto/aes"
	"encoding/binary"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

const (
	C1F2SelectorUser uint32 = 0xe3cfae50
	C1F2SelectorKey  uint32 = 0x00000002
	A775SelectorUser uint32 = 0xa775eea7
	A775SelectorKey  uint32 = 0x00000005
	c1f2BuyerName           = "Anonymous"

	PermasignProfileC1F2 = "c1f2"
	PermasignProfileA775 = "a775"
)

var c1f2AccountCredential = [aes.BlockSize]byte{
	0xc1, 0xf2, 0xfa, 0x8a, 0x95, 0x45, 0x28, 0x6e,
	0xbd, 0xc7, 0xdc, 0x59, 0xef, 0xc4, 0xca, 0x3e,
}

var a775AccountCredential = [aes.BlockSize]byte{
	0x33, 0x66, 0x60, 0xd5, 0x64, 0x62, 0xb2, 0xf3,
	0x6a, 0xcb, 0xe9, 0x95, 0xda, 0x0d, 0x07, 0xde,
}

// C1F2Selector returns the 3u AirFair keybag selector (e3cfae50:00000002).
func C1F2Selector() SINFSelector {
	return SINFSelector{User: C1F2SelectorUser, Key: C1F2SelectorKey}
}

// A775Selector returns the i4 AirFair keybag selector (a775eea7:00000005).
func A775Selector() SINFSelector {
	return SINFSelector{User: A775SelectorUser, Key: A775SelectorKey}
}

type permasignTarget struct {
	name       string
	selector   SINFSelector
	credential [aes.BlockSize]byte
}

var (
	c1f2PermasignTarget = permasignTarget{
		name:       PermasignProfileC1F2,
		selector:   C1F2Selector(),
		credential: c1f2AccountCredential,
	}
	a775PermasignTarget = permasignTarget{
		name:       PermasignProfileA775,
		selector:   A775Selector(),
		credential: a775AccountCredential,
	}
)

func resolvePermasignTarget(raw string) (permasignTarget, error) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "", "c1f2", "3u", "threeu":
		return c1f2PermasignTarget, nil
	case "a775", "i4":
		return a775PermasignTarget, nil
	default:
		return permasignTarget{}, fmt.Errorf("unsupported AirFair permasign profile %q (expected a775/i4 or c1f2/3u)", raw)
	}
}

// C1F2PrepareOptions configures offline re-personalization of encrypted IPA
// SINF records to an AirFair shared credential and selector (3u c1f2 or i4 a775).
type C1F2PrepareOptions struct {
	InputPath          string
	OutputPath         string
	CredentialPath     string
	ModelPath          string
	TargetProfile      string
	KeepITunesMetadata bool
	Force              bool
	Progress           func(OperationProgress)
}

type C1F2SINFRecordReport struct {
	Path                        string `json:"path"`
	OriginalSelector            string `json:"original_selector"`
	TargetSelector              string `json:"target_selector"`
	AlreadyC1F2                 bool   `json:"already_c1f2"`
	AlreadyTarget               bool   `json:"already_target"`
	InputBytes                  int    `json:"input_bytes"`
	OutputBytes                 int    `json:"output_bytes"`
	OriginalMode                uint32 `json:"original_mode"`
	ConvertedMode               uint32 `json:"converted_mode"`
	RightsSuffixRemovedBytes    int    `json:"rights_suffix_removed_bytes"`
	PrivateKeyMaterialPreserved bool   `json:"private_key_material_preserved"`
}

type C1F2PrepareResult struct {
	Schema                string                 `json:"schema"`
	Success               bool                   `json:"success"`
	OutputPath            string                 `json:"output_path"`
	InputSHA256           string                 `json:"input_sha256"`
	OutputSHA256          string                 `json:"output_sha256"`
	TargetProfile         string                 `json:"target_profile"`
	TargetSelector        string                 `json:"target_selector"`
	ITunesMetadataRemoved bool                   `json:"itunes_metadata_removed"`
	Records               []C1F2SINFRecordReport `json:"records"`
	MachOModified         bool                   `json:"mach_o_modified"`
}

type unwrappedSINFPrivate struct {
	innerKey  [16]byte
	innerIVIV [16]byte
	innerTMPR [16]byte
}

func (u *unwrappedSINFPrivate) zero() {
	if u == nil {
		return
	}
	clear(u.innerKey[:])
	clear(u.innerIVIV[:])
	clear(u.innerTMPR[:])
}

func c1f2AnonymousName() []byte {
	name := make([]byte, 256)
	copy(name, c1f2BuyerName)
	return name
}

func unwrapSINFWithCredential(blob, outerRights, outerName, outerIVIV, priv, credential []byte) (unwrappedSINFPrivate, error) {
	var out unwrappedSINFPrivate
	var encrypted []byte
	var trailer []byte
	switch len(priv) {
	case 448:
		encrypted = priv
	case 440:
		if !bytes.Equal(priv[432:], make([]byte, 8)) {
			return out, fmt.Errorf("440-byte SINF private record has non-zero trailer")
		}
		encrypted = priv[:432]
		trailer = priv[432:]
	default:
		return out, fmt.Errorf("unsupported SINF private record size %d", len(priv))
	}
	_ = blob
	cleartext, err := macOSSINFCrypt(encrypted, credential, outerName, outerIVIV, false)
	if err != nil {
		return out, err
	}
	if len(trailer) > 0 {
		cleartext = append(cleartext, trailer...)
	}
	defer clear(cleartext)
	privateFields, err := validateMacOSSINFPrivate(cleartext, outerRights)
	if err != nil {
		return out, err
	}
	keyBytes, err := macOSSINFField(cleartext, privateFields, "key ")
	if err != nil {
		return out, err
	}
	ivBytes, err := macOSSINFField(cleartext, privateFields, "iviv")
	if err != nil {
		return out, err
	}
	tmprBytes, err := macOSSINFField(cleartext, privateFields, "tmpr")
	if err != nil {
		return out, err
	}
	copy(out.innerKey[:], keyBytes)
	copy(out.innerIVIV[:], ivBytes)
	copy(out.innerTMPR[:], tmprBytes)
	return out, nil
}

func unwrapSINFWithLegacyModel(model currentSINFModel, source, outerRights []byte) (unwrappedSINFPrivate, error) {
	var out unwrappedSINFPrivate
	if len(source) < 48 {
		return out, fmt.Errorf("%w: priv source is too short", errCurrentSINFProfileMismatch)
	}
	bodyBytes := len(source) - aes.BlockSize
	trailerBytes := bodyBytes % aes.BlockSize
	ciphertextBytes := bodyBytes - trailerBytes
	if ciphertextBytes < 2*aes.BlockSize || (trailerBytes != 0 && trailerBytes != 8) {
		return out, fmt.Errorf("%w: priv block geometry is invalid", errCurrentSINFProfileMismatch)
	}
	encodedBytes := aes.BlockSize + ciphertextBytes
	trailer := source[encodedBytes:]
	for _, value := range trailer {
		if value != 0 {
			return out, fmt.Errorf("%w: priv trailer is not zero", errCurrentSINFProfileMismatch)
		}
	}
	logical := make([]byte, encodedBytes)
	var decrypted, plaintext []byte
	defer func() {
		clear(logical)
		clear(decrypted)
		clear(plaintext)
	}()
	for index, value := range source[:encodedBytes] {
		position := index % aes.BlockSize
		external := value ^ model.whitening[position]
		logical[index] = model.inputDecode[position*256+int(external)]
	}
	var err error
	decrypted, err = aesCBCDecrypt(logical[aes.BlockSize:], model.key[:], logical[:aes.BlockSize])
	if err != nil {
		return out, fmt.Errorf("decode current SINF model: %w", err)
	}
	plaintext = make([]byte, len(decrypted)+len(trailer))
	copy(plaintext, decrypted)
	copy(plaintext[len(decrypted):], trailer)

	expectedAtoms := [...]struct {
		typ   string
		sizes []int
	}{
		{"key ", []int{24}},
		{"iviv", []int{24}},
		{"tmpr", []int{24}},
		{"righ", []int{88, 96}},
		{"name", []int{264}},
	}
	cursor := 0
	var privateRights []byte
	for index, expected := range expectedAtoms {
		atom, parseErr := parseClearAtom(plaintext, cursor, len(plaintext))
		if parseErr != nil {
			return out, fmt.Errorf("%w: plaintext atom %d: %v", errCurrentSINFProfileMismatch, index, parseErr)
		}
		validSize := false
		for _, size := range expected.sizes {
			validSize = validSize || atom.end-cursor == size
		}
		if atom.typ != expected.typ || !validSize {
			return out, fmt.Errorf("%w: plaintext has invalid %s atom", errCurrentSINFProfileMismatch, expected.typ)
		}
		payload := plaintext[cursor+8 : atom.end]
		switch expected.typ {
		case "key ":
			copy(out.innerKey[:], payload)
		case "iviv":
			copy(out.innerIVIV[:], payload)
		case "tmpr":
			copy(out.innerTMPR[:], payload)
		case "righ":
			privateRights = payload
		}
		cursor = atom.end
	}
	if cursor != len(plaintext) {
		return out, fmt.Errorf("%w: plaintext has trailing data", errCurrentSINFProfileMismatch)
	}
	if !bytes.Equal(privateRights, outerRights) {
		return out, fmt.Errorf("%w: SINF visible and private rights differ", errCurrentSINFProfileMismatch)
	}
	return out, nil
}

func unwrapSINFWithV3Model(model currentSINFModel, sinf []byte, fields []sinfAtom, outerRights []byte) (unwrappedSINFPrivate, error) {
	var out unwrappedSINFPrivate
	private, err := uniqueAtom(fields, "priv")
	if err != nil {
		return out, err
	}
	start64 := int64(model.sourceOffset)
	end64 := start64 + int64(model.sourceBytes)
	if start64 < int64(private.start) || start64 > int64(private.end) ||
		end64 < start64 || end64 > int64(len(sinf)) {
		return out, fmt.Errorf("%w: version 3 source has invalid bounds", errCurrentSINFProfileMismatch)
	}
	source := sinf[int(start64):int(end64)]
	if len(source) != currentSINFV3SourceBytes {
		return out, fmt.Errorf("%w: version 3 source has invalid geometry", errCurrentSINFProfileMismatch)
	}
	block, err := aes.NewCipher(model.key[:])
	if err != nil {
		return out, fmt.Errorf("decode current SINF version 3 model: %w", err)
	}
	internal := make([]byte, len(source))
	plaintext := make([]byte, len(source))
	defer func() {
		clear(internal)
		clear(plaintext)
	}()
	for offset := 0; offset < len(source); offset += aes.BlockSize {
		block.Decrypt(internal[offset:offset+aes.BlockSize], source[offset:offset+aes.BlockSize])
	}
	for index, value := range internal {
		position := index % aes.BlockSize
		external := model.outputEncode[position*256+int(value)] ^ model.outputMask[index]
		plaintext[index] = model.postDecode[position*256+int(external)] ^ model.finalXOR
	}
	if err := validateCurrentSINFV3Plaintext(plaintext); err != nil {
		return out, fmt.Errorf("%w: %v", errCurrentSINFProfileMismatch, err)
	}
	if len(outerRights) < 80 || !bytes.Equal(plaintext[96:176], outerRights[:80]) {
		return out, fmt.Errorf("%w: version 3 SINF visible and private rights differ", errCurrentSINFProfileMismatch)
	}
	copy(out.innerKey[:], plaintext[24:40])
	copy(out.innerIVIV[:], plaintext[48:64])
	copy(out.innerTMPR[:], plaintext[72:88])
	return out, nil
}

func verifyPermasignSINF(blob []byte, target permasignTarget) (unwrappedSINFPrivate, error) {
	var out unwrappedSINFPrivate
	fields, err := parseSINFFields(blob)
	if err != nil {
		return out, err
	}
	expected := [...]string{"user", "key ", "iviv", "righ", "name", "priv"}
	if len(fields) != len(expected) {
		return out, fmt.Errorf("%s SINF has %d fields, want %d", target.name, len(fields), len(expected))
	}
	for index, typ := range expected {
		if fields[index].typ != typ {
			return out, fmt.Errorf("%s SINF field %d is %q, want %q", target.name, index, fields[index].typ, typ)
		}
	}
	selector, err := sinfSelector(blob, fields)
	if err != nil {
		return out, err
	}
	if selector != target.selector {
		return out, fmt.Errorf("%s SINF selector is %s, want %s", target.name, selector.Identifier(), target.selector.Identifier())
	}
	rights, err := macOSSINFField(blob, fields, "righ")
	if err != nil {
		return out, err
	}
	name, err := macOSSINFField(blob, fields, "name")
	if err != nil {
		return out, err
	}
	iviv, err := macOSSINFField(blob, fields, "iviv")
	if err != nil {
		return out, err
	}
	priv, err := macOSSINFField(blob, fields, "priv")
	if err != nil {
		return out, err
	}
	if len(iviv) != aes.BlockSize || len(rights) != 80 || len(name) != 256 || len(priv) != 440 {
		return out, fmt.Errorf("%s SINF has invalid geometry", target.name)
	}
	if !bytes.Equal(name, c1f2AnonymousName()) {
		return out, fmt.Errorf("%s SINF buyer name is not %q", target.name, c1f2BuyerName)
	}
	out, err = unwrapSINFWithCredential(blob, rights, name, iviv, priv, target.credential[:])
	if err != nil {
		return out, err
	}
	return out, nil
}

func verifyC1F2SINF(blob []byte) (unwrappedSINFPrivate, error) {
	return verifyPermasignSINF(blob, c1f2PermasignTarget)
}

func verifyA775SINF(blob []byte) (unwrappedSINFPrivate, error) {
	return verifyPermasignSINF(blob, a775PermasignTarget)
}

func buildPermasignSINFFromUnwrapped(blob []byte, outer []sinfAtom, outerIVIV, outerRights []byte, unwrapped unwrappedSINFPrivate, target permasignTarget, originalSelector SINFSelector, alreadyTarget bool) ([]byte, C1F2SINFRecordReport, error) {
	var report C1F2SINFRecordReport
	expectedRights := [...]string{"veID", "plat", "aver", "tran", "sing", "song", "tool", "medi", "mode", "hi32"}
	if len(outerRights) != 80 && len(outerRights) != 88 {
		return nil, report, fmt.Errorf("SINF rights have %d bytes, want 80 or 88", len(outerRights))
	}
	for index, typ := range expectedRights {
		if string(outerRights[index*8:index*8+4]) != typ {
			return nil, report, fmt.Errorf("SINF right %d is %q, want %q", index, string(outerRights[index*8:index*8+4]), typ)
		}
	}
	modeAt, err := macOSSINFRightsValue(outerRights[:80], "mode")
	if err != nil {
		return nil, report, err
	}
	originalMode := binary.BigEndian.Uint32(outerRights[modeAt : modeAt+4])
	normalizedRights := append([]byte(nil), outerRights[:80]...)
	binary.BigEndian.PutUint32(normalizedRights[modeAt:modeAt+4], 0)

	anonymousName := c1f2AnonymousName()
	header := make([]byte, 16)
	copy(header[0:4], "itun")
	binary.BigEndian.PutUint32(header[4:8], 12)
	copy(header[8:12], "vers")
	binary.BigEndian.PutUint32(header[12:16], 1)

	normalizedClear := make([]byte, 0, 440)
	normalizedClear = append(normalizedClear, header...)
	normalizedClear = append(normalizedClear, macOSSINFAtom("key ", unwrapped.innerKey[:])...)
	normalizedClear = append(normalizedClear, macOSSINFAtom("iviv", unwrapped.innerIVIV[:])...)
	normalizedClear = append(normalizedClear, macOSSINFAtom("tmpr", unwrapped.innerTMPR[:])...)
	normalizedClear = append(normalizedClear, macOSSINFAtom("righ", normalizedRights)...)
	normalizedClear = append(normalizedClear, macOSSINFAtom("name", anonymousName)...)
	defer clear(normalizedClear)

	if len(normalizedClear) != 440 || !bytes.Equal(normalizedClear[432:], make([]byte, 8)) {
		return nil, report, fmt.Errorf("%s SINF private cleartext has invalid geometry", target.name)
	}
	encrypted, err := macOSSINFCrypt(normalizedClear[:432], target.credential[:], anonymousName, outerIVIV, true)
	if err != nil {
		return nil, report, err
	}
	private := append(encrypted, normalizedClear[432:]...)
	defer clear(private)

	userBytes := make([]byte, 4)
	keyBytes := make([]byte, 4)
	binary.BigEndian.PutUint32(userBytes, target.selector.User)
	binary.BigEndian.PutUint32(keyBytes, target.selector.Key)

	var scheme []byte
	scheme = append(scheme, macOSSINFAtom("user", userBytes)...)
	scheme = append(scheme, macOSSINFAtom("key ", keyBytes)...)
	scheme = append(scheme, macOSSINFAtom("iviv", outerIVIV)...)
	scheme = append(scheme, macOSSINFAtom("righ", normalizedRights)...)
	scheme = append(scheme, macOSSINFAtom("name", anonymousName)...)
	scheme = append(scheme, macOSSINFAtom("priv", private)...)

	var rootPayload []byte
	for _, field := range outer {
		payload := blob[field.start:field.end]
		if field.typ == "schi" {
			payload = scheme
		}
		rootPayload = append(rootPayload, macOSSINFAtom(field.typ, payload)...)
	}
	result := macOSSINFAtom("sinf", rootPayload)
	verified, err := verifyPermasignSINF(result, target)
	defer verified.zero()
	if err != nil {
		clear(result)
		return nil, report, fmt.Errorf("verify %s SINF: %w", target.name, err)
	}
	if verified != unwrapped {
		clear(result)
		return nil, report, fmt.Errorf("%s SINF altered inner private key material", target.name)
	}
	report = C1F2SINFRecordReport{
		OriginalSelector:            originalSelector.Identifier(),
		TargetSelector:              target.selector.Identifier(),
		AlreadyC1F2:                 alreadyTarget && target.selector == C1F2Selector(),
		AlreadyTarget:               alreadyTarget,
		InputBytes:                  len(blob),
		OutputBytes:                 len(result),
		OriginalMode:                originalMode,
		ConvertedMode:               0,
		RightsSuffixRemovedBytes:    len(outerRights) - 80,
		PrivateKeyMaterialPreserved: true,
	}
	return result, report, nil
}

func repersonalizePermasignSINF(blob []byte, target permasignTarget, credential []byte, packs [][]byte) ([]byte, C1F2SINFRecordReport, error) {
	var report C1F2SINFRecordReport
	roots, err := sinfAtoms(blob, 0, len(blob))
	if err != nil {
		return nil, report, err
	}
	if len(roots) != 1 || roots[0].typ != "sinf" || roots[0].start != 8 || roots[0].end != len(blob) {
		return nil, report, fmt.Errorf("SINF must contain one complete root atom")
	}
	outer, err := sinfAtoms(blob, roots[0].start, roots[0].end)
	if err != nil {
		return nil, report, err
	}
	schi, err := uniqueAtom(outer, "schi")
	if err != nil {
		return nil, report, err
	}
	fields, err := sinfAtoms(blob, schi.start, schi.end)
	if err != nil {
		return nil, report, err
	}
	selector, err := sinfSelector(blob, fields)
	if err != nil {
		return nil, report, err
	}
	allowedFields := map[string]bool{
		"user": true, "key ": true, "iviv": true, "righ": true, "name": true, "priv": true,
		"crdt": true, "asdt": true,
	}
	values := make(map[string][]byte, len(fields))
	for _, field := range fields {
		if !allowedFields[field.typ] {
			return nil, report, fmt.Errorf("unsupported SINF field %q", field.typ)
		}
		if _, exists := values[field.typ]; exists {
			return nil, report, fmt.Errorf("duplicate SINF field %q", field.typ)
		}
		values[field.typ] = blob[field.start:field.end]
	}
	for _, req := range []string{"user", "key ", "iviv", "righ", "name", "priv"} {
		if _, ok := values[req]; !ok {
			return nil, report, fmt.Errorf("SINF is missing required field %q", req)
		}
	}
	if len(values["iviv"]) != aes.BlockSize || len(values["name"]) != 256 {
		return nil, report, fmt.Errorf("SINF has unsupported IV or buyer name geometry")
	}

	// Fast path: already wrapped under target (works even without an enrollment model).
	if selector == target.selector {
		if existing, verifyErr := verifyPermasignSINF(blob, target); verifyErr == nil {
			defer existing.zero()
			return buildPermasignSINFFromUnwrapped(blob, outer, values["iviv"], values["righ"], existing, target, selector, true)
		}
	}

	if credential != nil {
		unwrapped, unwrapErr := unwrapSINFWithCredential(blob, values["righ"], values["name"], values["iviv"], values["priv"], credential)
		defer unwrapped.zero()
		if unwrapErr != nil {
			return nil, report, unwrapErr
		}
		return buildPermasignSINFFromUnwrapped(blob, outer, values["iviv"], values["righ"], unwrapped, target, selector, false)
	}

	// Built-in shared credentials (c1f2 ⇄ a775 cross-conversion without an enrollment model).
	for _, builtin := range []permasignTarget{c1f2PermasignTarget, a775PermasignTarget} {
		if unwrapped, unwrapErr := unwrapSINFWithCredential(blob, values["righ"], values["name"], values["iviv"], values["priv"], builtin.credential[:]); unwrapErr == nil {
			defer unwrapped.zero()
			return buildPermasignSINFFromUnwrapped(blob, outer, values["iviv"], values["righ"], unwrapped, target, selector, false)
		}
	}

	if len(packs) == 0 {
		return nil, report, fmt.Errorf("SINF selector %s requires a matching FairPlay model", selector.Identifier())
	}

	var selected *unwrappedSINFPrivate
	defer func() {
		if selected != nil {
			selected.zero()
		}
	}()
	matching := 0
	var lastErr error
	for index, pack := range packs {
		model, parseErr := parseCurrentSINFModel(pack)
		if parseErr != nil {
			return nil, report, fmt.Errorf("parse FairPlay model %d: %w", index, parseErr)
		}
		if model.hasSelector && model.selector != selector {
			continue
		}
		matching++
		var candidate unwrappedSINFPrivate
		var unwrapErr error
		if model.version == 3 {
			candidate, unwrapErr = unwrapSINFWithV3Model(model, blob, fields, values["righ"])
		} else {
			candidate, unwrapErr = unwrapSINFWithLegacyModel(model, values["priv"], values["righ"])
			if unwrapErr != nil && model.version == 2 {
				derivedCred := make([]byte, aes.BlockSize)
				for pos, v := range model.key {
					derivedCred[pos] = v ^ 0x30
				}
				candidate, unwrapErr = unwrapSINFWithCredential(blob, values["righ"], values["name"], values["iviv"], values["priv"], derivedCred)
				clear(derivedCred)
			}
		}
		if unwrapErr != nil {
			candidate.zero()
			lastErr = unwrapErr
			continue
		}
		if selected != nil && *selected != candidate {
			candidate.zero()
			return nil, report, fmt.Errorf("multiple enrollment models produce conflicting keys for SINF selector %s", selector.Identifier())
		}
		copyCandidate := candidate
		candidate.zero()
		if selected != nil {
			selected.zero()
		}
		selected = &copyCandidate
	}
	if selected != nil {
		return buildPermasignSINFFromUnwrapped(blob, outer, values["iviv"], values["righ"], *selected, target, selector, false)
	}
	if matching == 0 {
		return nil, report, fmt.Errorf("no enrollment model matches SINF selector %s", selector.Identifier())
	}
	return nil, report, fmt.Errorf("matching enrollment model could not decode SINF selector %s: %w", selector.Identifier(), lastErr)
}

func repersonalizeC1F2SINF(blob []byte, credential []byte, packs [][]byte) ([]byte, C1F2SINFRecordReport, error) {
	return repersonalizePermasignSINF(blob, c1f2PermasignTarget, credential, packs)
}

func validateC1F2PreparePaths(options C1F2PrepareOptions) (C1F2PrepareOptions, error) {
	if err := checkPlatform(); err != nil {
		return options, err
	}
	if options.CredentialPath != "" && options.ModelPath != "" {
		return options, errors.New("provide either a FairPlay credential or an enrollment model, not both")
	}
	type prepareInput struct {
		value          *string
		allowDirectory bool
	}
	inputs := []prepareInput{{&options.InputPath, false}}
	if options.CredentialPath != "" {
		inputs = append(inputs, prepareInput{&options.CredentialPath, false})
	} else if options.ModelPath != "" {
		inputs = append(inputs, prepareInput{&options.ModelPath, true})
	}
	for _, input := range inputs {
		resolved, err := canonicalPath(*input.value)
		if err != nil {
			return options, err
		}
		info, err := os.Stat(resolved)
		if err != nil {
			return options, err
		}
		if !input.allowDirectory && !info.Mode().IsRegular() {
			return options, fmt.Errorf("c1f2 preparation input must be a regular file: %s", resolved)
		}
		if input.allowDirectory && !info.Mode().IsRegular() && !info.IsDir() {
			return options, fmt.Errorf("c1f2 preparation model must be a regular file or directory: %s", resolved)
		}
		*input.value = resolved
	}
	if options.CredentialPath != "" {
		credentialInfo, err := os.Stat(options.CredentialPath)
		if err != nil {
			return options, err
		}
		if credentialInfo.Mode().Perm()&0o077 != 0 {
			return options, fmt.Errorf("FairPlay credential must not be accessible by group or other users")
		}
	}
	info, err := os.Lstat(options.OutputPath)
	if err != nil && !os.IsNotExist(err) {
		return options, err
	}
	if err == nil && !info.Mode().IsRegular() {
		return options, fmt.Errorf("c1f2 preparation output must be a regular file, not a symlink or directory")
	}
	resolved, err := canonicalPath(options.OutputPath)
	if err != nil {
		return options, err
	}
	for _, input := range inputs {
		if pathsAlias(resolved, *input.value) {
			return options, fmt.Errorf("refusing to overwrite c1f2 preparation input or private state")
		}
	}
	if info != nil && !options.Force {
		return options, fmt.Errorf("refusing to replace %s", resolved)
	}
	options.OutputPath = resolved
	return options, nil
}

// PrepareC1F2IPA re-personalizes every SINF record in an IPA under the selected
// AirFair shared credential (3u c1f2 e3cfae50:00000002 or i4 a775 a775eea7:00000005,
// Anonymous) while keeping all Mach-O binaries and Apple code signatures byte-identical.
func PrepareC1F2IPA(options C1F2PrepareOptions) (C1F2PrepareResult, error) {
	var result C1F2PrepareResult
	target, err := resolvePermasignTarget(options.TargetProfile)
	if err != nil {
		return result, err
	}
	emit := func(phase, message string, completed, total int) {
		if options.Progress != nil {
			options.Progress(OperationProgress{
				Phase:     phase,
				Message:   message,
				Completed: completed,
				Total:     total,
			})
		}
	}
	emit("stage", "正在校验输入 IPA 与模型", 0, 0)
	options, err = validateC1F2PreparePaths(options)
	if err != nil {
		return result, err
	}

	var credential []byte
	var packs [][]byte
	if options.CredentialPath != "" {
		credential, err = os.ReadFile(options.CredentialPath)
		if err != nil {
			return result, fmt.Errorf("read FairPlay credential: %w", err)
		}
		defer clear(credential)
		if len(credential) != aes.BlockSize {
			return result, fmt.Errorf("FairPlay credential must contain exactly 16 bytes")
		}
	} else if options.ModelPath != "" {
		info, statErr := os.Stat(options.ModelPath)
		if statErr != nil {
			return result, statErr
		}
		if info.IsDir() {
			packs, err = readEnrollmentModelRegistry(options.ModelPath)
		} else {
			var pack []byte
			pack, err = readEnrollmentModel(options.ModelPath)
			if err == nil {
				packs = [][]byte{pack}
			}
		}
		if err != nil {
			return result, err
		}
		defer clearModelPacks(packs)
	}

	inputHash, err := fileSHA256(options.InputPath)
	if err != nil {
		return result, err
	}
	source, err := zip.OpenReader(options.InputPath)
	if err != nil {
		return result, err
	}
	defer source.Close()

	seen := make(map[string]bool, len(source.File))
	replacements := make(map[string][]byte)
	defer func() {
		for _, replacement := range replacements {
			clear(replacement)
		}
	}()

	var reports []C1F2SINFRecordReport
	metadataRemoved := false
	for _, file := range source.File {
		if seen[file.Name] {
			return result, fmt.Errorf("IPA contains duplicate ZIP member %q", file.Name)
		}
		seen[file.Name] = true
		if !options.KeepITunesMetadata && file.Name == "iTunesMetadata.plist" {
			metadataRemoved = true
			continue
		}
		if !strings.Contains(file.Name, "/SC_Info/") || !strings.HasSuffix(strings.ToLower(file.Name), ".sinf") {
			continue
		}
		if file.UncompressedSize64 > maximumMacOSSINFBytes {
			return result, fmt.Errorf("SINF %q exceeds the %d-byte limit", file.Name, maximumMacOSSINFBytes)
		}
		blob, readErr := zipBytes(file)
		if readErr != nil {
			return result, readErr
		}
		converted, report, convertErr := repersonalizePermasignSINF(blob, target, credential, packs)
		clear(blob)
		if convertErr != nil {
			return result, fmt.Errorf("convert %s: %w", file.Name, convertErr)
		}
		report.Path = file.Name
		replacements[file.Name] = converted
		reports = append(reports, report)
	}
	if len(reports) == 0 {
		return result, fmt.Errorf("IPA contains no SINF records (decrypted IPAs without SINF cannot be permasigned via FairPlay)")
	}

	emit("stage", fmt.Sprintf("正在写入 %s 永久签名 IPA", target.name), 0, 0)
	if err := os.MkdirAll(filepath.Dir(options.OutputPath), 0o700); err != nil {
		return result, err
	}
	temporary, err := os.CreateTemp(filepath.Dir(options.OutputPath), fmt.Sprintf(".unfairplay-%s-*.ipa", target.name))
	if err != nil {
		return result, err
	}
	temporaryPath := temporary.Name()
	defer os.Remove(temporaryPath)
	defer temporary.Close()
	if err := temporary.Chmod(0o600); err != nil {
		return result, err
	}

	writer := zip.NewWriter(temporary)
	totalEntries := len(source.File)
	for index, file := range source.File {
		if !options.KeepITunesMetadata && file.Name == "iTunesMetadata.plist" {
			continue
		}
		if replacement, replace := replacements[file.Name]; replace {
			header := zip.FileHeader{
				Name:     file.Name,
				Method:   file.Method,
				Modified: file.Modified,
			}
			header.SetMode(file.Mode())
			target, createErr := writer.CreateHeader(&header)
			if createErr != nil {
				return result, createErr
			}
			if _, writeErr := target.Write(replacement); writeErr != nil {
				return result, writeErr
			}
		} else {
			if copyErr := writer.Copy(file); copyErr != nil {
				return result, copyErr
			}
		}
		if (index+1)%64 == 0 || index+1 == totalEntries {
			emit("convert", "正在打包永久签名 IPA", index+1, totalEntries)
		}
	}
	if err := writer.Close(); err != nil {
		return result, err
	}
	if err := temporary.Sync(); err != nil {
		return result, err
	}
	if err := temporary.Close(); err != nil {
		return result, err
	}
	outputHash, err := fileSHA256(temporaryPath)
	if err != nil {
		return result, err
	}
	if _, err := validateC1F2PreparePaths(options); err != nil {
		return result, err
	}
	if err := publishFiles([]stagedFile{{temporary: temporaryPath, destination: options.OutputPath}}, options.Force); err != nil {
		return result, err
	}
	return C1F2PrepareResult{
		Schema:                "unfairplay-c1f2-preparation-v1",
		Success:               true,
		OutputPath:            options.OutputPath,
		InputSHA256:           inputHash,
		OutputSHA256:          outputHash,
		TargetProfile:         target.name,
		TargetSelector:        target.selector.Identifier(),
		ITunesMetadataRemoved: metadataRemoved,
		Records:               reports,
		MachOModified:         false,
	}, nil
}
