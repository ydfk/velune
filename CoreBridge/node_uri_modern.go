package corebridge

import (
	"encoding/hex"
	"regexp"
	"strconv"
	"strings"
)

func (entry *checkedNodeURI) conversionText() string {
	if entry.encoded != "" {
		return entry.encoded
	}
	return entry.url.String()
}
func (entry *checkedNodeURI) checkModern() error {
	query := entry.query
	switch entry.url.Scheme {
	case "hysteria2":
		if !allowedNodeQuery(query, "sni insecure obfs obfs-password pinSHA256 alpn up down") {
			return invalidNodeURI("unsupportedParameters")
		}
		if entry.url.User.Username() == "" {
			return invalidNodeURI("invalidCredentials")
		}
		obfs := query.Get("obfs")
		if obfs != "" && obfs != "salamander" {
			return invalidNodeURI("unsupportedParameters")
		}
		if (obfs == "") != (query.Get("obfs-password") == "") {
			return invalidNodeURI("invalidParameters")
		}
		for _, key := range []string{"up", "down"} {
			if value := query.Get(key); value != "" && !validNodeBandwidth(value) {
				return invalidNodeURI("invalidParameters")
			}
		}
		if !validNodePin(query.Get("pinSHA256")) {
			return invalidNodeURI("invalidParameters")
		}
	case "tuic":
		if !allowedNodeQuery(query, "congestion_control alpn sni disable_sni udp_relay_mode allow_insecure") {
			return invalidNodeURI("unsupportedParameters")
		}
		password, present := entry.url.User.Password()
		if !present || password == "" || !nodeUUID(entry.url.User.Username()) {
			return invalidNodeURI("invalidCredentials")
		}
		switch query.Get("congestion_control") {
		case "", "cubic", "new_reno", "bbr":
		default:
			return invalidNodeURI("unsupportedParameters")
		}
		switch query.Get("udp_relay_mode") {
		case "", "native", "quic":
		default:
			return invalidNodeURI("unsupportedParameters")
		}
		if value := query.Get("disable_sni"); value != "" && value != "0" && value != "1" {
			return invalidNodeURI("invalidParameters")
		}
		if query.Get("disable_sni") == "1" && query.Get("sni") != "" {
			return invalidNodeURI("invalidParameters")
		}
	case "anytls":
		if !allowedNodeQuery(query, "sni insecure hpkp") {
			return invalidNodeURI("unsupportedParameters")
		}
		if _, present := entry.url.User.Password(); present || entry.url.User.Username() == "" {
			return invalidNodeURI("invalidCredentials")
		}
		if !validNodePin(query.Get("hpkp")) {
			return invalidNodeURI("invalidParameters")
		}
	}
	for _, key := range []string{"insecure", "allow_insecure"} {
		if value := query.Get(key); value != "" {
			if _, err := strconv.ParseBool(value); err != nil {
				return invalidNodeURI("invalidParameters")
			}
		}
	}
	return nil
}
func (entry *checkedNodeURI) applyModern(node map[string]any) {
	switch entry.url.Scheme {
	case "hysteria2":
		// 上游使用 User.String() 保留密码的百分号转义；这里采用已解码认证值。
		password := entry.url.User.Username()
		if suffix, present := entry.url.User.Password(); present {
			password += ":" + suffix
		}
		node["password"] = password
	case "anytls":
		delete(node, "username")
	case "vmess":
		if entry.query.Get("fp") != "" {
			node["client-fingerprint"] = entry.query.Get("fp")
		}
	}
	for _, key := range []string{"insecure", "allow_insecure"} {
		if value := entry.query.Get(key); value != "" {
			insecure, _ := strconv.ParseBool(value)
			node["skip-cert-verify"] = insecure
		}
	}
}
func validNodePin(value string) bool {
	if value == "" {
		return true
	}
	decoded, err := hex.DecodeString(strings.ReplaceAll(value, ":", ""))
	return err == nil && len(decoded) == 32
}

var nodeBandwidthPattern = regexp.MustCompile(`^(\d{1,12})(?:\s*([KMGT]?)([Bb])ps)?$`)

func validNodeBandwidth(value string) bool {
	matches := nodeBandwidthPattern.FindStringSubmatch(value)
	if matches == nil {
		return false
	}
	number, err := strconv.ParseUint(matches[1], 10, 64)
	if err != nil {
		return false
	}
	unit := uint64(1_000_000)
	if matches[3] != "" {
		unit = 1
		for _, symbol := range "KMGT" {
			if matches[2] == "" {
				break
			}
			unit *= 1000
			if matches[2] == string(symbol) {
				break
			}
		}
	}
	// 保持单位运算有界，避免上游整数溢出或静默回退。
	limit := uint64(125_000_000_000)
	if matches[3] != "B" {
		limit *= 8
	}
	return number <= limit/unit
}
func knownVMessCipher(value string) bool {
	switch value {
	case "auto", "none", "aes-128-gcm", "chacha20-poly1305":
		return true
	}
	return false
}
