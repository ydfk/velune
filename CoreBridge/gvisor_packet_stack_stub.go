//go:build !with_gvisor

package corebridge

import tun "github.com/metacubex/sing-tun"

// newPreferredPacketStack 在未启用 with_gvisor 构建标签时回退到低内存 mipstack。
func newPreferredPacketStack(options tun.StackOptions, flow *PacketFlow) tun.Stack {
	return newLowMemoryMipstack(options, flow)
}
