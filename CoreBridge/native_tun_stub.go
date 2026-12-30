//go:build !darwin || ios

package corebridge

import "errors"

var (
	ErrPermissionDenied     = errors.New("root privileges required for native TUN")
	ErrNativeTunFailed      = errors.New("native TUN failed to start")
	ErrNativeTunUnsupported = errors.New("native TUN is not supported on this platform")
)

// NativeTunOptions 在非 macOS 平台保留同构声明，便于 C 桥接统一编译。
type NativeTunOptions struct {
	Stack           string `json:"stack"`
	MTU             int    `json:"mtu"`
	StrictRoute     bool   `json:"strictRoute"`
	EnableMixedPort bool   `json:"enableMixedPort"`
	MixedPort       int    `json:"mixedPort"`
	AllowLAN        bool   `json:"allowLAN"`
	EnableTun       *bool  `json:"tunEnabled,omitempty"`
}

func (o NativeTunOptions) shouldEnableTun() bool {
	return o.EnableTun == nil || *o.EnableTun
}

func ParseNativeTunOptionsForBridge(_ []byte) (NativeTunOptions, error) {
	return NativeTunOptions{}, ErrNativeTunUnsupported
}

func StartNativeTun(_ []byte, _ string, _ NativeTunOptions) (*Runtime, string, int, error) {
	return nil, "", 0, ErrNativeTunUnsupported
}

func (r *Runtime) SetNativeTunEnabled(_ bool, _ NativeTunOptions) (string, int, error) {
	return "", 0, ErrNativeTunUnsupported
}
