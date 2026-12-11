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
)

// 独立 Go 标准库向量，用于核对 Apple 侧派生、文件头与认证加解密。
func main() {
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
