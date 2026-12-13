package corebridge

import (
	"encoding/hex"
	"net/url"
	"strconv"
	"strings"
	"unicode"
)

func (entry *checkedNodeURI) checkTransport(trojan bool) error {
	query := entry.query
	network := query.Get("type")
	if network == "" {
		network = "tcp"
	}
	switch network {
	case "tcp", "ws", "httpupgrade", "grpc":
	case "http", "h2":
		if trojan {
			return invalidNodeURI("unsupportedParameters")
		}
	default:
		return invalidNodeURI("unsupportedParameters")
	}
	header := query.Get("headerType")
	if header != "" && header != "none" && header != "http" {
		return invalidNodeURI("unsupportedParameters")
	}
	http := network == "tcp" && header == "http"
	if header == "http" && network != "tcp" {
		return invalidNodeURI("invalidParameters")
	}
	if query.Get("method") != "" && !http {
		return invalidNodeURI("invalidParameters")
	}
	if query.Get("flow") != "" && network != "tcp" {
		return invalidNodeURI("invalidParameters")
	}
	if network != "ws" && network != "httpupgrade" {
		if query.Get("ed") != "" || query.Get("eh") != "" {
			return invalidNodeURI("invalidParameters")
		}
	} else if value := query.Get("ed"); value != "" {
		size, err := strconv.Atoi(value)
		if err != nil || size < 0 || size > 65535 {
			return invalidNodeURI("invalidParameters")
		}
	}
	if query.Get("serviceName") != "" && network != "grpc" {
		return invalidNodeURI("invalidParameters")
	}
	if network == "grpc" || (network == "tcp" && !http) {
		if query.Get("host") != "" || query.Get("path") != "" {
			return invalidNodeURI("invalidParameters")
		}
	}
	if value := query.Get("allowInsecure"); value != "" {
		if _, err := strconv.ParseBool(value); err != nil {
			return invalidNodeURI("invalidParameters")
		}
	}
	if value := query.Get("fp"); value != "" && !knownNodeFingerprint(value) {
		return invalidNodeURI("unsupportedParameters")
	}
	if value := query.Get("pcs"); value != "" {
		decoded, err := hex.DecodeString(strings.ReplaceAll(value, ":", ""))
		if err != nil || len(decoded) != 32 {
			return invalidNodeURI("invalidParameters")
		}
	}
	// HTTP 字段拒绝换行与其他控制字符；密码保持原值，不用参数值构造错误。
	for _, key := range strings.Fields("host sni eh serviceName method alpn") {
		if strings.IndexFunc(query.Get(key), unicode.IsControl) >= 0 {
			return invalidNodeURI("invalidParameters")
		}
	}
	return nil
}
func knownNodeFingerprint(value string) bool {
	switch value {
	case "chrome", "firefox", "safari", "ios", "android", "edge", "360", "qq", "random", "randomized", "none":
		return true
	}
	return false
}

func checkSSPlugin(text string) (map[string]any, error) {
	parts := strings.Split(text, ";")
	if len(parts) < 2 {
		return nil, invalidNodeURI("unsupportedParameters")
	}
	kind := parts[0]
	if kind != "obfs-local" && kind != "simple-obfs" && kind != "v2ray-plugin" {
		return nil, invalidNodeURI("unsupportedParameters")
	}
	options := map[string]string{}
	for _, field := range parts[1:] {
		key, value, hasValue := strings.Cut(field, "=")
		if key == "" {
			return nil, invalidNodeURI("invalidParameters")
		}
		if _, present := options[key]; present {
			return nil, invalidNodeURI("invalidParameters")
		}
		if key == "tls" {
			if hasValue {
				return nil, invalidNodeURI("invalidParameters")
			}
		} else if !hasValue {
			return nil, invalidNodeURI("invalidParameters")
		}
		options[key] = value
	}
	values := url.Values{}
	for key, value := range options {
		values[key] = []string{value}
	}
	if kind != "v2ray-plugin" {
		if !allowedNodeQuery(values, "obfs obfs-host") || (options["obfs"] != "http" && options["obfs"] != "tls") {
			return nil, invalidNodeURI("unsupportedParameters")
		}
		return map[string]any{"mode": options["obfs"], "host": options["obfs-host"]}, nil
	}
	if !allowedNodeQuery(values, "mode host path tls") {
		return nil, invalidNodeURI("unsupportedParameters")
	}
	mode := options["mode"]
	if mode == "" {
		mode = "websocket"
	}
	if mode != "websocket" {
		return nil, invalidNodeURI("unsupportedParameters")
	}
	_, tls := options["tls"]
	return map[string]any{"mode": mode, "host": options["host"], "path": options["path"], "tls": tls}, nil
}
func (entry *checkedNodeURI) apply(node map[string]any) {
	if entry.url.Scheme == "ss" {
		if entry.plugin != nil {
			node["plugin-opts"] = entry.plugin
		}
		return
	}
	entry.applyModern(node)
	if value := entry.query.Get("allowInsecure"); value != "" {
		insecure, _ := strconv.ParseBool(value)
		node["skip-cert-verify"] = insecure
	}
	if entry.url.Scheme == "trojan" && (entry.query.Get("type") == "ws" || entry.query.Get("type") == "httpupgrade") {
		// 固定转换器未传递 Trojan WS Host，桥接补齐已明确支持的字段。
		if options, ok := node["ws-opts"].(map[string]any); ok {
			if headers, ok := options["headers"].(map[string]any); ok {
				headers["Host"] = entry.query.Get("host")
			}
		}
	}
}
