//go:build ios

package corebridge

// iOS 主应用及隧道扩展需兼顾系统内存配额，使用适中的平台容量上限。
const (
	MaxConfigurationSize = 32 * 1024 * 1024
	MaxResourceCount     = 256
	MaxResourceSize      = 64 * 1024 * 1024
	MaxResourceTotal     = 256 * 1024 * 1024
)
