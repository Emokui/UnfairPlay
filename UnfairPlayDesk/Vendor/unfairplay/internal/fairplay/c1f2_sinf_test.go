package fairplay

import (
	"archive/zip"
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"encoding/binary"
	"os"
	"path/filepath"
	"testing"
)

func buildNamedRights80(mode uint32) []byte {
	rights := make([]byte, 80)
	for index, typ := range []string{"veID", "plat", "aver", "tran", "sing", "song", "tool", "medi", "mode", "hi32"} {
		copy(rights[index*8:index*8+4], typ)
		binary.BigEndian.PutUint32(rights[index*8+4:index*8+8], uint32(index+1))
	}
	binary.BigEndian.PutUint32(rights[8*8+4:8*8+8], mode)
	return rights
}

func TestRepersonalizeC1F2SINFWithV2CredentialAndModel(t *testing.T) {
	credential := macOSTestCredential()
	original := macOSTestCurrentSINF(t, credential, 9)
	modelPack := macOSTestVersion2Model(t, credential)

	convertedByCred, report1, err := repersonalizeC1F2SINF(original, credential, nil)
	if err != nil {
		t.Fatalf("repersonalize by credential: %v", err)
	}
	convertedByModel, report2, err := repersonalizeC1F2SINF(original, nil, [][]byte{modelPack})
	if err != nil {
		t.Fatalf("repersonalize by V2 model: %v", err)
	}
	if !bytes.Equal(convertedByCred, convertedByModel) {
		t.Fatal("credential and V2 model conversions produced different c1f2 SINFs")
	}
	if report1.TargetSelector != "e3cfae50:00000002" || report2.AlreadyC1F2 ||
		report1.OriginalMode != 9 || report1.ConvertedMode != 0 || report1.RightsSuffixRemovedBytes != 8 {
		t.Fatalf("unexpected c1f2 report: %+v", report1)
	}
	unwrapped, err := verifyC1F2SINF(convertedByModel)
	if err != nil {
		t.Fatalf("verifyC1F2SINF: %v", err)
	}
	wantKey := [16]byte{0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff}
	if unwrapped.innerKey != wantKey {
		t.Fatalf("innerKey = %x, want %x", unwrapped.innerKey, wantKey)
	}

	// Idempotent fast-path when already c1f2 without any model:
	reconverted, report3, err := repersonalizeC1F2SINF(convertedByModel, nil, nil)
	if err != nil {
		t.Fatalf("repersonalize already-c1f2 without model: %v", err)
	}
	if !report3.AlreadyC1F2 || !bytes.Equal(reconverted, convertedByModel) {
		t.Fatalf("idempotent c1f2 reconversion mismatch: report=%+v", report3)
	}
}

func TestRepersonalizeC1F2SINFWithWhiteboxLegacyAndV3Models(t *testing.T) {
	innerKey := [16]byte{0x21, 0x2c, 0xff, 0xa4, 0x19, 0x29, 0xce, 0xa2, 0x82, 0x33, 0xdf, 0x15, 0xce, 0xd0, 0xb8, 0xde}
	innerIV := [16]byte{0x7a, 0xac, 0xdf, 0xc6, 0xb4, 0x60, 0xfd, 0x02, 0x25, 0x26, 0x41, 0x22, 0x67, 0x4e, 0xcc, 0x58}
	innerTMPR := [16]byte{0x4b, 0xb9, 0x41, 0x77, 0x97, 0xdb, 0x51, 0x6a, 0xc8, 0xb7, 0xa6, 0x9a, 0xc2, 0xf1, 0x38, 0xf2}
	outerIV := [16]byte{0x21, 0xe9, 0xc8, 0x47, 0x4c, 0xe2, 0x3d, 0xa0, 0xa2, 0x4f, 0x84, 0x41, 0x2a, 0x84, 0x9a, 0xa0}
	rights88 := append(buildNamedRights80(3), []byte{1, 2, 3, 4, 5, 6, 7, 8}...)
	buyerName := make([]byte, 256)
	copy(buyerName, "Original Buyer")

	// 1. Whitebox V2 model (non-trivial whitening + inputDecode)
	model := syntheticLegacyModel()
	selector := SINFSelector{User: 0xdeadbeef, Key: 0x0000000a}
	clearAtoms := append(macOSSINFAtom("key ", innerKey[:]), macOSSINFAtom("iviv", innerIV[:])...)
	clearAtoms = append(clearAtoms, macOSSINFAtom("tmpr", innerTMPR[:])...)
	clearAtoms = append(clearAtoms, macOSSINFAtom("righ", rights88)...)
	clearAtoms = append(clearAtoms, macOSSINFAtom("name", buyerName)...)
	block, err := aes.NewCipher(model.key[:])
	if err != nil {
		t.Fatal(err)
	}
	iv0 := [16]byte{0xaa, 0xbb, 0xcc, 0xdd, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0x00, 0xee, 0xff}
	ct := make([]byte, len(clearAtoms))
	cipher.NewCBCEncrypter(block, iv0[:]).CryptBlocks(ct, clearAtoms)
	logical := append(append([]byte(nil), iv0[:]...), ct...)
	protected := make([]byte, len(logical))
	for i, v := range logical {
		pos := i % aes.BlockSize
		for cand, dec := range model.inputDecode[pos*256 : (pos+1)*256] {
			if dec == v {
				protected[i] = byte(cand) ^ model.whitening[pos]
				break
			}
		}
	}
	uBytes := make([]byte, 4)
	kBytes := make([]byte, 4)
	binary.BigEndian.PutUint32(uBytes, selector.User)
	binary.BigEndian.PutUint32(kBytes, selector.Key)
	schi := append(macOSSINFAtom("user", uBytes), macOSSINFAtom("key ", kBytes)...)
	schi = append(schi, macOSSINFAtom("iviv", outerIV[:])...)
	schi = append(schi, macOSSINFAtom("righ", rights88)...)
	schi = append(schi, macOSSINFAtom("name", buyerName)...)
	schi = append(schi, macOSSINFAtom("priv", protected)...)
	root := append(macOSSINFAtom("frma", []byte("game")), macOSSINFAtom("schi", schi)...)
	root = append(root, macOSSINFAtom("sign", make([]byte, 128))...)
	sinfV2 := macOSSINFAtom("sinf", root)
	v2Pack := selectorBoundModelPack(t, selector)

	c1f2FromV2, _, err := repersonalizeC1F2SINF(sinfV2, nil, [][]byte{v2Pack})
	if err != nil {
		t.Fatalf("whitebox V2 c1f2 conversion: %v", err)
	}
	u2, err := verifyC1F2SINF(c1f2FromV2)
	if err != nil {
		t.Fatal(err)
	}
	if u2.innerKey != innerKey || u2.innerIVIV != innerIV || u2.innerTMPR != innerTMPR {
		t.Fatalf("whitebox V2 unwrapped mismatch: %+v", u2)
	}

	// 2. V3 model
	sinfV3Base, v3Pack := syntheticCurrentSINFV3Fixture(t, selector, innerKey)
	// Replace outer righ in sinfV3Base + v3Pack plaintext with valid named rights80
	rights80 := buildNamedRights80(5)
	privV3 := make([]byte, 440)
	for i := range privV3 {
		privV3[i] = byte(i*17 + 3)
	}
	schiV3 := append(macOSSINFAtom("user", uBytes), macOSSINFAtom("key ", kBytes)...)
	schiV3 = append(schiV3, macOSSINFAtom("iviv", outerIV[:])...)
	schiV3 = append(schiV3, macOSSINFAtom("righ", rights80)...)
	schiV3 = append(schiV3, macOSSINFAtom("name", buyerName)...)
	schiV3 = append(schiV3, macOSSINFAtom("priv", privV3)...)
	sinfV3 := macOSSINFAtom("sinf", append(append(macOSSINFAtom("frma", []byte("game")), macOSSINFAtom("schi", schiV3)...), macOSSINFAtom("sign", make([]byte, 128))...))
	_ = sinfV3Base
	fieldsV3, err := parseSINFFields(sinfV3)
	if err != nil {
		t.Fatal(err)
	}
	privAtom, err := uniqueAtom(fieldsV3, "priv")
	if err != nil {
		t.Fatal(err)
	}
	srcOff := privAtom.start + 8
	binary.LittleEndian.PutUint32(v3Pack[56:60], uint32(srcOff))
	ptV3 := make([]byte, currentSINFV3SourceBytes)
	copy(ptV3[0:4], "itun")
	binary.BigEndian.PutUint32(ptV3[4:8], 12)
	copy(ptV3[8:12], "vers")
	binary.BigEndian.PutUint32(ptV3[12:16], 1)
	for _, f := range []struct {
		off  int
		size uint32
		typ  string
	}{{16, 24, "key "}, {40, 24, "iviv"}, {64, 24, "tmpr"}, {88, 88, "righ"}, {176, 264, "name"}} {
		binary.BigEndian.PutUint32(ptV3[f.off:f.off+4], f.size)
		copy(ptV3[f.off+4:f.off+8], f.typ)
	}
	copy(ptV3[24:40], innerKey[:])
	copy(ptV3[48:64], innerIV[:])
	copy(ptV3[72:88], innerTMPR[:])
	copy(ptV3[96:176], rights80)
	aesBlk, err := aes.NewCipher(v3Pack[68:84])
	if err != nil {
		t.Fatal(err)
	}
	srcBytes := sinfV3[srcOff : srcOff+currentSINFV3SourceBytes]
	internal := make([]byte, currentSINFV3SourceBytes)
	for off := 0; off < len(srcBytes); off += aes.BlockSize {
		aesBlk.Decrypt(internal[off:off+aes.BlockSize], srcBytes[off:off+aes.BlockSize])
	}
	maskStart := 84 + 16*256
	for i := range internal {
		v3Pack[maskStart+i] = internal[i] ^ ptV3[i] ^ v3Pack[64]
	}

	c1f2FromV3, _, err := repersonalizeC1F2SINF(sinfV3, nil, [][]byte{v3Pack})
	if err != nil {
		t.Fatalf("V3 c1f2 conversion: %v", err)
	}
	u3, err := verifyC1F2SINF(c1f2FromV3)
	if err != nil {
		t.Fatal(err)
	}
	if u3.innerKey != innerKey || u3.innerIVIV != innerIV || u3.innerTMPR != innerTMPR {
		t.Fatalf("V3 unwrapped mismatch: %+v", u3)
	}
}

func TestPrepareC1F2IPAStripsITunesMetadataAndPreservesMachO(t *testing.T) {
	dir := t.TempDir()
	cred := macOSTestCredential()
	modelPath := filepath.Join(dir, "fairplay-enrollment.bin")
	if err := os.WriteFile(modelPath, macOSTestVersion2Model(t, cred), 0o600); err != nil {
		t.Fatal(err)
	}
	inPath := filepath.Join(dir, "App.ipa")
	outPath := filepath.Join(dir, "App.c1f2.ipa")
	f, err := os.OpenFile(inPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	zw := zip.NewWriter(f)
	entries := map[string][]byte{
		"iTunesMetadata.plist":                  []byte("<?xml version=\"1.0\"?><plist><dict><key>appleId</key><string>secret@example.com</string></dict></plist>"),
		"Payload/App.app/App":                   []byte("unchanged-mach-o-payload"),
		"Payload/App.app/SC_Info/App.sinf":      macOSTestCurrentSINF(t, cred, 4),
		"Payload/App.app/_CodeSignature/CodeResources": []byte("unchanged-code-resources"),
	}
	for name, body := range entries {
		w, createErr := zw.Create(name)
		if createErr != nil {
			t.Fatal(createErr)
		}
		if _, writeErr := w.Write(body); writeErr != nil {
			t.Fatal(writeErr)
		}
	}
	if err := zw.Close(); err != nil {
		t.Fatal(err)
	}
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}

	res, err := PrepareC1F2IPA(C1F2PrepareOptions{
		InputPath:  inPath,
		OutputPath: outPath,
		ModelPath:  modelPath,
	})
	if err != nil {
		t.Fatalf("PrepareC1F2IPA: %v", err)
	}
	if !res.Success || !res.ITunesMetadataRemoved || res.TargetSelector != "e3cfae50:00000002" || len(res.Records) != 1 {
		t.Fatalf("unexpected PrepareC1F2IPA result: %+v", res)
	}

	zr, err := zip.OpenReader(outPath)
	if err != nil {
		t.Fatal(err)
	}
	defer zr.Close()
	foundSINF := false
	for _, zf := range zr.File {
		if zf.Name == "iTunesMetadata.plist" {
			t.Fatal("iTunesMetadata.plist was not stripped from c1f2 IPA")
		}
		data, readErr := zipBytes(zf)
		if readErr != nil {
			t.Fatal(readErr)
		}
		switch zf.Name {
		case "Payload/App.app/App":
			if !bytes.Equal(data, entries[zf.Name]) {
				t.Fatal("Mach-O payload was modified")
			}
		case "Payload/App.app/SC_Info/App.sinf":
			foundSINF = true
			if _, verifyErr := verifyC1F2SINF(data); verifyErr != nil {
				t.Fatalf("converted SINF failed verification: %v", verifyErr)
			}
		}
	}
	if !foundSINF {
		t.Fatal("output IPA missing converted SINF")
	}

	// Model-free cross-conversion: c1f2 IPA -> i4 a775 IPA -> 3u c1f2 IPA without any model or credential
	a775Path := filepath.Join(dir, "App.a775.ipa")
	a775Res, err := PrepareC1F2IPA(C1F2PrepareOptions{
		InputPath:     outPath,
		OutputPath:    a775Path,
		TargetProfile: "i4",
	})
	if err != nil {
		t.Fatalf("PrepareC1F2IPA c1f2->a775 without model: %v", err)
	}
	if !a775Res.Success || a775Res.TargetProfile != "a775" || a775Res.TargetSelector != "a775eea7:00000005" ||
		len(a775Res.Records) != 1 || a775Res.Records[0].AlreadyTarget || a775Res.Records[0].OriginalSelector != "e3cfae50:00000002" {
		t.Fatalf("unexpected c1f2->a775 result: %+v", a775Res)
	}

	// Idempotent a775 -> a775 without model
	a775IdemPath := filepath.Join(dir, "App-idem.a775.ipa")
	a775IdemRes, err := PrepareC1F2IPA(C1F2PrepareOptions{
		InputPath:     a775Path,
		OutputPath:    a775IdemPath,
		TargetProfile: "a775",
	})
	if err != nil {
		t.Fatalf("PrepareC1F2IPA a775->a775 idempotent: %v", err)
	}
	if len(a775IdemRes.Records) != 1 || !a775IdemRes.Records[0].AlreadyTarget || a775IdemRes.Records[0].AlreadyC1F2 {
		t.Fatalf("expected AlreadyTarget=true, AlreadyC1F2=false for a775 idempotent run: %+v", a775IdemRes.Records[0])
	}

	// Direct model -> a775 conversion must match c1f2 -> a775 SINF bytes identically
	directA775Path := filepath.Join(dir, "App-direct.a775.ipa")
	directA775Res, err := PrepareC1F2IPA(C1F2PrepareOptions{
		InputPath:     inPath,
		OutputPath:    directA775Path,
		ModelPath:     modelPath,
		TargetProfile: "a775",
	})
	if err != nil || !directA775Res.Success {
		t.Fatalf("PrepareC1F2IPA direct model->a775: %v", err)
	}

	readSINF := func(p string) []byte {
		r, openErr := zip.OpenReader(p)
		if openErr != nil {
			t.Fatal(openErr)
		}
		defer r.Close()
		for _, f := range r.File {
			if f.Name == "Payload/App.app/SC_Info/App.sinf" {
				b, rErr := zipBytes(f)
				if rErr != nil {
					t.Fatal(rErr)
				}
				return b
			}
		}
		t.Fatalf("missing SINF in %s", p)
		return nil
	}
	sinfCross := readSINF(a775Path)
	sinfDirect := readSINF(directA775Path)
	if !bytes.Equal(sinfCross, sinfDirect) {
		t.Fatal("c1f2->a775 and model->a775 produced different SINF bytes")
	}
	unwrappedA775, err := verifyA775SINF(sinfCross)
	if err != nil {
		t.Fatalf("verifyA775SINF: %v", err)
	}
	wantKey := [16]byte{0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff}
	if unwrappedA775.innerKey != wantKey {
		t.Fatalf("a775 innerKey = %x, want %x", unwrappedA775.innerKey, wantKey)
	}

	// Cross-convert a775 back to c1f2 without model
	backToC1F2Path := filepath.Join(dir, "App-back.c1f2.ipa")
	if _, err := PrepareC1F2IPA(C1F2PrepareOptions{
		InputPath:     a775Path,
		OutputPath:    backToC1F2Path,
		TargetProfile: "3u",
	}); err != nil {
		t.Fatalf("PrepareC1F2IPA a775->c1f2 without model: %v", err)
	}
	if !bytes.Equal(readSINF(backToC1F2Path), readSINF(outPath)) {
		t.Fatal("a775->c1f2 round-trip SINF bytes differed from original c1f2 SINF")
	}
}
