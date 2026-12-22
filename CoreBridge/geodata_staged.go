package corebridge

import (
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
	// Geo 文件可达 16 MiB。按已核对的大小一次分配，避免扩容时同时保留多份数据库。
	opened, err := file.Stat()
	if err != nil || !os.SameFile(info, opened) || opened.Size() != info.Size() {
		return nil, ErrResource
	}
	content := make([]byte, int(opened.Size()))
	if _, err := io.ReadFull(file, content); err != nil {
		return nil, ErrResource
	}
	var extra [1]byte
	if n, err := file.Read(extra[:]); n != 0 || err != io.EOF {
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
		path, byteCount, actualSHA, err := hashStagedGeoFile(directory, request)
		if err != nil {
			return nil, err
		}
		if byteCount > MaxResourceTotal-total {
			return nil, ErrConfigurationLimit
		}
		total += byteCount
		item := geoAssetManifest{Name: request.Name, Filename: request.Filename, ByteCount: byteCount, SHA256: actualSHA}
		if old, exists := expected[item.Name]; exists && old != item {
			return nil, ErrResource
		}
		// 借助只读 mmap 进行结构校验，避免主 App 准备阶段出现数十 MiB 堆内存尖峰。
		if err := withMmapReadOnly(path, byteCount, func(mapped []byte) error {
			_, err := validateGeoAsset(item.Name, mapped)
			return err
		}); err != nil {
			return nil, err
		}
		result.Files = append(result.Files, item)
	}
	return result, nil
}
