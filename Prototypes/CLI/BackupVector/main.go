package main

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/pbkdf2"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
)

// 独立 Go 标准库向量，用于核对 Apple 侧派生、文件头与认证加解密。
func main() {
	if len(os.Args) == 3 && os.Args[1] == "verify-system-export" {
		verifySystemExport(os.Args[2])
		return
	}
	if len(os.Args) != 1 {
		panic("expected no arguments, or verify-system-export with a synthetic file path")
	}
	const password = "velune test fixture"
	plaintext := []byte(`{"createdAt":0,"id":"01234567-89ab-cdef-8123-456789abcdef","profiles":[{"collection":{"favorites":[],"pins":[],"profileID":"11234567-89ab-cdef-8123-456789abcdef","schemaVersion":1,"sortOrders":{}},"name":"Interop fixture","order":0,"profileID":"11234567-89ab-cdef-8123-456789abcdef","schemaVersion":1,"source":"local","sourceRevisionID":"21234567-89ab-cdef-8123-456789abcdef","yaml":"cnVsZXM6CiAgLSBNQVRDSCxESVJFQ1QK"}],"schemaVersion":1}`)
	salt, nonce := make([]byte, 32), make([]byte, 12)
	for i := range salt {
		salt[i] = byte(i)
	}
	for i := range nonce {
		nonce[i] = byte(160 + i)
	}
	key, err := pbkdf2.Key(sha256.New, password, salt, 600000, 32)
	if err != nil {
		panic(err)
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		panic(err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		panic(err)
	}
	header := make([]byte, 68)
	copy(header, []byte("VELUNEBK"))
	binary.BigEndian.PutUint16(header[8:10], 1)
	header[10], header[11] = 1, 1
	binary.BigEndian.PutUint32(header[12:16], 600000)
	copy(header[16:48], salt)
	copy(header[48:60], nonce)
	binary.BigEndian.PutUint64(header[60:68], uint64(len(plaintext)+16))
	file := append(header, gcm.Seal(nil, nonce, plaintext, header)...)
	result := map[string]string{"password": password, "plaintextHex": hex.EncodeToString(plaintext), "keyHex": hex.EncodeToString(key), "fileHex": hex.EncodeToString(file)}
	output, err := json.MarshalIndent(result, "", "  ")
	if err != nil {
		panic(err)
	}
	fmt.Println(string(output))
}

// 只验证公开测试口令的系统导出物，不接受真实口令，也不输出解密原文。
func verifySystemExport(path string) {
	name := filepath.Base(path)
	if !strings.HasPrefix(name, "Velune System ") || !strings.HasSuffix(name, ".velunebackup") {
		panic("not a named system-test export")
	}
	f, err := os.Open(path)
	if err != nil {
		panic("cannot open synthetic export")
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() < 85 || info.Size() > 64*1024*1024+84 {
		panic("invalid synthetic export size or type")
	}
	data, err := io.ReadAll(io.LimitReader(f, 64*1024*1024+85))
	if err != nil || len(data) != int(info.Size()) {
		panic("cannot read bounded synthetic export")
	}
	header := data[:68]
	if string(header[:8]) != "VELUNEBK" || binary.BigEndian.Uint16(header[8:10]) != 1 || header[10] != 1 || header[11] != 1 || binary.BigEndian.Uint32(header[12:16]) != 600000 || binary.BigEndian.Uint64(header[60:68]) != uint64(len(data)-68) {
		panic("unsupported synthetic export header")
	}
	key, err := pbkdf2.Key(sha256.New, "velune test fixture", header[16:48], 600000, 32)
	if err != nil {
		panic("synthetic KDF failed")
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		panic("synthetic AES failed")
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		panic("synthetic GCM failed")
	}
	plain, err := gcm.Open(nil, header[48:60], data[68:], header)
	if err != nil {
		panic("synthetic export authentication failed")
	}
	var archive struct {
		SchemaVersion int
		Profiles      []struct {
			Name, Source string
			YAML         []byte
		}
	}
	if json.Unmarshal(plain, &archive) != nil || archive.SchemaVersion != 1 || len(archive.Profiles) != 1 || archive.Profiles[0].Name != "Node UI fixture" || archive.Profiles[0].Source != "local" || len(archive.Profiles[0].YAML) == 0 {
		panic("unexpected synthetic archive content")
	}
	result := map[string]any{"passed": true, "filename": name, "bytes": len(data), "mode": fmt.Sprintf("%04o", info.Mode().Perm()), "fileSHA256": fmt.Sprintf("%x", sha256.Sum256(data)), "yamlSHA256": fmt.Sprintf("%x", sha256.Sum256(archive.Profiles[0].YAML)), "profiles": len(archive.Profiles)}
	output, err := json.MarshalIndent(result, "", "  ")
	if err != nil {
		panic("cannot encode synthetic result")
	}
	fmt.Println(string(output))
}
