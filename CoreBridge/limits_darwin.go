//go:build !ios

package corebridge

// macOS 等桌面端内存充裕，使用更高的配置与资源容量上限。
const (
	MaxConfigurationSize = 64 * 1024 * 1024
	MaxResourceCount     = 512
	MaxResourceSize      = 128 * 1024 * 1024
	MaxResourceTotal     = 512 * 1024 * 1024
)
