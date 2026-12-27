package corebridge

import (
	L "github.com/metacubex/mihomo/log"
	"strings"
)

// 只输出固定代码，不保存原文、哈希或任何自由字段；未知消息也不能绕过此边界。
func classifyLog(event L.Event) (kind, reason string) {
	text := event.Payload
	if len(text) > 1024 {
		text = text[:1024]
	}
	kind = "other"
	reason = "none"
	switch {
	case strings.HasPrefix(text, "[TCP]"):
		kind = "tcp"
	case strings.HasPrefix(text, "[UDP]"):
		kind = "udp"
	case strings.HasPrefix(text, "[DNS]") || strings.HasPrefix(text, "[DNS Server]") || strings.HasPrefix(text, "Start DNS server"):
		kind = "dns"
	case strings.HasPrefix(text, "[Rule]"):
		kind = "rule"
	case strings.HasPrefix(text, "[Metadata"):
		kind = "metadata"
	case strings.HasPrefix(text, "Start initial ") || strings.HasPrefix(text, "initial proxy provider ") || strings.HasPrefix(text, "initial rule provider "):
		kind = "provider"
	case strings.HasPrefix(text, "Sniffer ") || strings.HasPrefix(text, "initial sniffer "):
		kind = "sniffer"
	}
	lower := strings.ToLower(text)
	if (kind == "tcp" || kind == "udp") && (strings.Contains(lower, "using reject") || strings.Contains(lower, "--> reject")) {
		reason = "reject"
		return
	}
	if event.LogLevel < L.WARNING {
		return
	}
	reason = "unknown"
	tail := lower
	if index := strings.LastIndex(tail, "error:"); index >= 0 {
		tail = tail[index+6:]
	}
	switch {
	case strings.Contains(tail, "timeout") || strings.Contains(tail, "deadline exceeded"):
		reason = "timeout"
	case strings.Contains(tail, "connection refused"):
		reason = "refused"
	case strings.Contains(tail, "connection reset") || strings.Contains(tail, "broken pipe") || strings.Contains(tail, " eof") || strings.HasSuffix(tail, ": eof"):
		reason = "reset"
	case strings.Contains(tail, "no route to host") || strings.Contains(tail, "network is unreachable") || strings.Contains(tail, "host is unreachable"):
		reason = "unreachable"
	case strings.Contains(tail, "tls") || strings.Contains(tail, "certificate"):
		reason = "tls"
	case strings.Contains(tail, "no such host") || strings.Contains(tail, "resolve"):
		reason = "resolve"
	case strings.Contains(tail, "context canceled"):
		reason = "canceled"
	case strings.Contains(tail, "authentication") || strings.Contains(tail, "unauthorized"):
		reason = "authentication"
	}
	return
}
