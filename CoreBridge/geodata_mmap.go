package corebridge

import (
	"crypto/sha256"
	"encoding/hex"
	"io"
	"os"
	"path/filepath"
	"syscall"
)

const geoStreamBufferSize = 64 * 1024

// validateStagedResourcePath 校验专属资源目录下的哈希文件名并返回绝对路径与文件信息。
func validateStagedResourcePath(directory string, request ResourceRequest) (string, os.FileInfo, error) {
	if !filepath.IsAbs(directory) || request.MaximumSize < 1 || request.MaximumSize > MaxResourceSize {
		return "", nil, ErrResource
	}
	resourceDirectory := filepath.Join(directory, "resources")
	dirInfo, err := os.Lstat(resourceDirectory)
	if err != nil || !dirInfo.IsDir() || dirInfo.Mode()&os.ModeSymlink != 0 {
		return "", nil, ErrResource
	}
	if request.Filename != filepath.Base(request.Filename) || len(request.Filename) != 68 {
		return "", nil, ErrResource
	}
	path := filepath.Join(resourceDirectory, request.Filename)
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() || info.Size() < 1 || info.Size() > int64(request.MaximumSize) {
		return "", nil, ErrResource
	}
	return path, info, nil
}

// stageAndHashGeoFile 使用固定 64 KiB 缓冲流式校验 Geo/规则资源 SHA-256，优先同卷硬链接零拷贝落地，跨卷时回退流式复制。
func stageAndHashGeoFile(directory string, request ResourceRequest, targetPath string) (int, string, error) {
	path, info, err := validateStagedResourcePath(directory, request)
	if err != nil {
		return 0, "", err
	}
	source, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return 0, "", ErrResource
	}
	defer source.Close()
	opened, err := source.Stat()
	if err != nil || !os.SameFile(info, opened) || opened.Size() != info.Size() {
		return 0, "", ErrResource
	}

	hasher := sha256.New()
	buffer := make([]byte, geoStreamBufferSize)
	total := int64(0)
	for {
		n, readErr := source.Read(buffer)
		if n > 0 {
			total += int64(n)
			if total > opened.Size() {
				return 0, "", ErrResource
			}
			_, _ = hasher.Write(buffer[:n])
		}
		if readErr == io.EOF {
			break
		}
		if readErr != nil {
			return 0, "", ErrResource
		}
	}
	if total != opened.Size() {
		return 0, "", ErrResource
	}
	afterStat, err := source.Stat()
	if err != nil || afterStat.Size() != opened.Size() || !afterStat.ModTime().Equal(opened.ModTime()) {
		return 0, "", ErrResource
	}
	digestHex := hex.EncodeToString(hasher.Sum(nil))

	// 同卷硬链接零拷贝落地并校验目标 inode 与已验证句柄一致，且不修改源 inode 权限。
	if err := os.Link(path, targetPath); err == nil {
		linkedInfo, statErr := os.Lstat(targetPath)
		if statErr != nil || !linkedInfo.Mode().IsRegular() || !os.SameFile(opened, linkedInfo) {
			_ = os.Remove(targetPath)
			return 0, "", ErrResource
		}
		return int(total), digestHex, nil
	}

	if _, err := source.Seek(0, io.SeekStart); err != nil {
		return 0, "", ErrResource
	}
	targetDir := filepath.Dir(targetPath)
	tmpFile, err := os.CreateTemp(targetDir, ".geo-stage-*")
	if err != nil {
		return 0, "", ErrResource
	}
	tmpPath := tmpFile.Name()
	committed := false
	defer func() {
		if !committed {
			_ = tmpFile.Close()
			_ = os.Remove(tmpPath)
		}
	}()

	copyHasher := sha256.New()
	copied := int64(0)
	for {
		n, readErr := source.Read(buffer)
		if n > 0 {
			copied += int64(n)
			if copied > opened.Size() {
				return 0, "", ErrResource
			}
			_, _ = copyHasher.Write(buffer[:n])
			if _, writeErr := tmpFile.Write(buffer[:n]); writeErr != nil {
				return 0, "", ErrResource
			}
		}
		if readErr == io.EOF {
			break
		}
		if readErr != nil {
			return 0, "", ErrResource
		}
	}
	if copied != opened.Size() || hex.EncodeToString(copyHasher.Sum(nil)) != digestHex {
		return 0, "", ErrResource
	}
	if err := tmpFile.Close(); err != nil {
		return 0, "", ErrResource
	}
	if err := os.Chmod(tmpPath, 0400); err != nil {
		return 0, "", ErrResource
	}
	if err := os.Rename(tmpPath, targetPath); err != nil {
		return 0, "", ErrResource
	}
	committed = true
	return int(copied), digestHex, nil
}

// hashStagedGeoFile 流式计算已暂存 Geo 资源的大小与 SHA-256，不把数据库载入 Go 堆。
func hashStagedGeoFile(directory string, request ResourceRequest) (string, int, string, error) {
	path, info, err := validateStagedResourcePath(directory, request)
	if err != nil {
		return "", 0, "", err
	}
	file, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return "", 0, "", ErrResource
	}
	defer file.Close()
	opened, err := file.Stat()
	if err != nil || !os.SameFile(info, opened) || opened.Size() != info.Size() {
		return "", 0, "", ErrResource
	}
	hasher := sha256.New()
	buffer := make([]byte, geoStreamBufferSize)
	total := int64(0)
	for {
		n, readErr := file.Read(buffer)
		if n > 0 {
			total += int64(n)
			if total > opened.Size() {
				return "", 0, "", ErrResource
			}
			_, _ = hasher.Write(buffer[:n])
		}
		if readErr == io.EOF {
			break
		}
		if readErr != nil {
			return "", 0, "", ErrResource
		}
	}
	if total != opened.Size() {
		return "", 0, "", ErrResource
	}
	return path, int(total), hex.EncodeToString(hasher.Sum(nil)), nil
}

// withMmapReadOnly 将只读文件映射到进程虚拟地址空间（0 Go 堆分配），回调返回后立即解除映射。
func withMmapReadOnly(path string, expectedSize int, fn func([]byte) error) error {
	if expectedSize < 1 || expectedSize > MaxResourceSize {
		return ErrResource
	}
	file, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return ErrResource
	}
	defer file.Close()
	opened, err := file.Stat()
	if err != nil || !opened.Mode().IsRegular() || opened.Size() != int64(expectedSize) {
		return ErrResource
	}
	mapped, err := syscall.Mmap(int(file.Fd()), 0, expectedSize, syscall.PROT_READ, syscall.MAP_SHARED)
	if err != nil {
		return ErrResource
	}
	defer func() {
		_ = syscall.Munmap(mapped)
	}()
	return fn(mapped)
}
