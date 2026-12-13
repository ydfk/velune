package corebridge

import (
	"crypto/sha256"
	"encoding/hex"
	"io"
	"os"
	"path/filepath"
	"syscall"
)

// 只读专属资源目录中的哈希文件名；所有资源格式沿用同一输入边界。
func readStagedResource(directory string, request ResourceRequest) ([]byte, error) {
	if !filepath.IsAbs(directory) || request.MaximumSize < 1 || request.MaximumSize > MaxResourceSize {
		return nil, ErrResource
	}
	resourceDirectory := filepath.Join(directory, "resources")
	info, err := os.Lstat(resourceDirectory)
	if err != nil || !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
		return nil, ErrResource
	}
	path := filepath.Join(resourceDirectory, request.Filename)
	if request.Filename != filepath.Base(request.Filename) || len(request.Filename) != 68 {
		return nil, ErrResource
	}
	info, err = os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() || info.Size() < 1 || info.Size() > int64(request.MaximumSize) {
		return nil, ErrResource
	}
	file, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return nil, ErrResource
	}
	defer file.Close()
	content, err := io.ReadAll(io.LimitReader(file, int64(request.MaximumSize)+1))
	if err != nil || len(content) < 1 || len(content) > request.MaximumSize {
		return nil, ErrResource
	}
	return content, nil
}
func validateGeoAsset(name string, data []byte) (int, error) {
	switch name {
	case "geosite":
		return validateGeoProto(data, true)
	case "geoip":
		return validateGeoProto(data, false)
	case "mmdb":
		return validateGeoMMDB(data, false)
	case "asn":
		return validateGeoMMDB(data, true)
	}
	return 0, ErrResourceUnsupported
}
func bindGeoAssets(content []byte, requests []ResourceRequest, directory string, existingBytes int) (*geoManifest, error) {
	if len(requests) == 0 {
		return nil, nil
	}
	previous, err := decodeGeoManifest(content)
	if err != nil {
		return nil, err
	}
	expected := map[string]geoAssetManifest{}
	if previous != nil {
		for _, file := range previous.Files {
			expected[file.Name] = file
		}
	}
	result := &geoManifest{SchemaVersion: 1, Files: []geoAssetManifest{}}
	total := existingBytes
	for _, request := range requests {
		data, err := readStagedResource(directory, request)
		if err != nil {
			return nil, err
		}
		if len(data) > MaxResourceTotal-total {
			return nil, ErrConfigurationLimit
		}
		total += len(data)
		digest := sha256.Sum256(data)
		item := geoAssetManifest{Name: request.Name, Filename: request.Filename, ByteCount: len(data), SHA256: hex.EncodeToString(digest[:])}
		if old, exists := expected[item.Name]; exists && old != item {
			return nil, ErrResource
		}
		if _, err := validateGeoAsset(item.Name, data); err != nil {
			return nil, err
		}
		result.Files = append(result.Files, item)
	}
	return result, nil
}
