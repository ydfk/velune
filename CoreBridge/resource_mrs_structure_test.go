package corebridge

import (
	"bytes"
	"encoding/binary"
	"net/netip"
	"testing"

	"github.com/klauspost/compress/zstd"
)

func TestMRSIPRangesRejectInvalidOrderFamilyAndLengths(t *testing.T) {
	valid := syntheticMRS(t, "ipcidr", "127.0.0.1/32\n192.0.2.0/24\n2001:db8::/32\n")
	decoder, err := zstd.NewReader(nil)
	if err != nil {
		t.Fatal(err)
	}
	defer decoder.Close()
	raw, err := decoder.DecodeAll(valid, nil)
	if err != nil {
		t.Fatal(err)
	}
	encoder, err := zstd.NewWriter(nil, zstd.WithEncoderConcurrency(1))
	if err != nil {
		t.Fatal(err)
	}
	defer encoder.Close()
	mutations := map[string]func([]byte){
		"negative-length":           func(b []byte) { binary.BigEndian.PutUint64(b[22:], ^uint64(0)) },
		"zero-length":               func(b []byte) { binary.BigEndian.PutUint64(b[22:], 0) },
		"length-beyond-data":        func(b []byte) { binary.BigEndian.PutUint64(b[22:], 100000) },
		"count-smaller-than-ranges": func(b []byte) { binary.BigEndian.PutUint64(b[5:], 1) },
		"from-greater-than-to":      func(b []byte) { value := netip.MustParseAddr("127.0.0.2").As16(); copy(b[30:46], value[:]) },
		"mixed-family":              func(b []byte) { value := netip.MustParseAddr("2001:db8::").As16(); copy(b[30:46], value[:]) },
		"overlapping":               func(b []byte) { copy(b[62:94], b[30:62]) },
		"unordered":                 func(b []byte) { a := bytes.Clone(b[30:62]); copy(b[30:62], b[62:94]); copy(b[62:94], a) },
	}
	for name, mutate := range mutations {
		t.Run(name, func(t *testing.T) {
			b := bytes.Clone(raw)
			mutate(b)
			if _, err := mrsResourcePayload(encoder.EncodeAll(b, nil), "ipcidr"); err == nil {
				t.Fatal("malformed IP range accepted")
			}
		})
	}
	for n := 0; n < len(raw); n++ {
		if _, err := mrsResourcePayload(encoder.EncodeAll(raw[:n], nil), "ipcidr"); err == nil {
			t.Fatalf("truncated IP MRS accepted at %d", n)
		}
	}
}

// 对解压后的结构变异再编码，避免压缩校验和挡住全部长度/位图输入。
func FuzzMRSDecodedStructures(f *testing.F) {
	decoder, err := zstd.NewReader(nil)
	if err != nil {
		f.Fatal(err)
	}
	defer decoder.Close()
	for index, item := range []struct{ behavior, text string }{{"domain", "+.example.test\nexact.test\n"}, {"ipcidr", "127.0.0.1/32\n2001:db8::/32\n"}} {
		raw, err := decoder.DecodeAll(syntheticMRS(f, item.behavior, item.text), nil)
		if err != nil {
			f.Fatal(err)
		}
		f.Add(raw, byte(index))
	}
	f.Add([]byte{}, byte(0))
	f.Fuzz(func(t *testing.T, decoded []byte, kind byte) {
		if len(decoded) > maxMRSDecodedSize+1 {
			t.Skip()
		}
		encoder, err := zstd.NewWriter(nil, zstd.WithEncoderConcurrency(1), zstd.WithWindowSize(1<<20))
		if err != nil {
			t.Fatal(err)
		}
		defer encoder.Close()
		behavior := "domain"
		if kind%2 == 1 {
			behavior = "ipcidr"
		}
		payload, err := mrsResourcePayload(encoder.EncodeAll(decoded, nil), behavior)
		if err == nil {
			if len(payload) == 0 || len(payload) > maxMRSRules {
				t.Fatal("successful payload outside rule budget")
			}
			total := 0
			for _, value := range payload {
				total += len(value)
			}
			if total > MaxConfigurationSize {
				t.Fatal("successful payload outside byte budget")
			}
		}
	})
}
