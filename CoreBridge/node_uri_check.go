package corebridge

import (
	"encoding/hex"
	"errors"
	"net"
	"net/url"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/metacubex/mihomo/common/convert"
)

type checkedNodeURI struct {
	url     *url.URL
	query   url.Values
	plugin  map[string]any
	encoded string
}

func invalidNodeURI(code string) error { return errors.New(code) }

func checkNodeURI(text string) (*checkedNodeURI, error) {
	scheme, body, found := strings.Cut(text, "://")
	if !found {
		return nil, invalidNodeURI("invalidURI")
	}
	scheme = strings.ToLower(scheme)
	switch scheme {
	case "ss", "vless", "trojan", "vmess", "hysteria2", "hy2", "tuic", "anytls":
	default:
		return nil, invalidNodeURI("unsupportedScheme")
	}
	if scheme == "hy2" {
		scheme = "hysteria2"
	}
	if scheme == "vmess" && !strings.Contains(body, "@") {
		return checkedVMessJSON(body)
	}
	var link *url.URL
	var err error
	if scheme == "ss" && !strings.Contains(strings.SplitN(strings.SplitN(body, "#", 2)[0], "?", 2)[0], "@") {
		link, err = legacySSURI(body)
	} else {
		link, err = url.Parse(scheme + "://" + body)
	}
	if err != nil || link == nil || link.User == nil || link.Opaque != "" || link.Hostname() == "" || (link.Path != "" && link.Path != "/") {
		return nil, invalidNodeURI("invalidURI")
	}
	if strings.ContainsAny(link.Hostname(), "%/@\\") || strings.IndexFunc(link.Hostname(), func(r rune) bool { return unicode.IsSpace(r) || unicode.IsControl(r) }) >= 0 {
		return nil, invalidNodeURI("invalidURI")
	}
	if strings.Contains(link.Hostname(), ":") && net.ParseIP(link.Hostname()) == nil {
		return nil, invalidNodeURI("invalidURI")
	}
	if scheme == "hysteria2" && link.Port() == "" {
		link.Host = net.JoinHostPort(link.Hostname(), "443")
	}
	if !utf8.ValidString(link.User.Username()) {
		return nil, invalidNodeURI("invalidCredentials")
	}
	if password, present := link.User.Password(); present && !utf8.ValidString(password) {
		return nil, invalidNodeURI("invalidCredentials")
	}
	port, err := strconv.Atoi(link.Port())
	if err != nil || port < 1 || port > 65535 {
		return nil, invalidNodeURI("invalidPort")
	}
	query, err := url.ParseQuery(link.RawQuery)
	if err != nil {
		return nil, invalidNodeURI("invalidParameters")
	}
	for key, values := range query {
		if key == "" || len(values) != 1 || !utf8.ValidString(key) || !utf8.ValidString(values[0]) {
			return nil, invalidNodeURI("invalidParameters")
		}
		if strings.IndexFunc(values[0], unicode.IsControl) >= 0 {
			return nil, invalidNodeURI("invalidParameters")
		}
	}
	entry := &checkedNodeURI{url: link, query: query}
	switch scheme {
	case "ss":
		err = entry.checkSS()
	case "vless", "vmess":
		err = entry.checkVShare()
	case "trojan":
		err = entry.checkTrojan()
	case "hysteria2", "tuic", "anytls":
		err = entry.checkModern()
	}
	if err != nil {
		return nil, err
	}
	return entry, nil
}

// 旧 SS 的整个 authority 是 Base64；先拆凭据再构建 URL，保留密码中的 @/#/百分号。
func legacySSURI(body string) (*url.URL, error) {
	rest, fragment, _ := strings.Cut(body, "#")
	encoded, query, _ := strings.Cut(rest, "?")
	decoded, ok := nodeURIBase64(strings.TrimSuffix(encoded, "/"))
	if !ok || !utf8.Valid(decoded) {
		return nil, invalidNodeURI("invalidURI")
	}
	authority := string(decoded)
	boundary := strings.LastIndexByte(authority, '@')
	if boundary < 0 {
		return nil, invalidNodeURI("invalidURI")
	}
	cipher, password, ok := strings.Cut(authority[:boundary], ":")
	if !ok {
		return nil, invalidNodeURI("invalidURI")
	}
	fragment, err := url.PathUnescape(fragment)
	if err != nil {
		return nil, invalidNodeURI("invalidURI")
	}
	return &url.URL{Scheme: "ss", Host: authority[boundary+1:], User: url.UserPassword(cipher, password), RawQuery: query, Fragment: fragment}, nil
}
func allowedNodeQuery(query url.Values, list string) bool {
	allowed := map[string]bool{}
	for _, key := range strings.Fields(list) {
		allowed[key] = true
	}
	for key := range query {
		if !allowed[key] {
			return false
		}
	}
	return true
}
func (entry *checkedNodeURI) checkSS() error {
	if !allowedNodeQuery(entry.query, "plugin udp-over-tcp uot") {
		return invalidNodeURI("unsupportedParameters")
	}
	cipher := entry.url.User.Username()
	password, present := entry.url.User.Password()
	if !present {
		decoded, ok := nodeURIBase64(cipher)
		if !ok || !utf8.Valid(decoded) {
			return invalidNodeURI("invalidCredentials")
		}
		cipher, password, present = strings.Cut(string(decoded), ":")
	}
	if !present || cipher == "" || password == "" || convert.VerifyMethod(cipher, password) != nil {
		return invalidNodeURI("invalidCredentials")
	}
	entry.url.User = url.UserPassword(cipher, password)
	if value, ok := entry.query["udp-over-tcp"]; ok && value[0] != "true" && value[0] != "false" {
		return invalidNodeURI("invalidParameters")
	}
	if value, ok := entry.query["uot"]; ok && value[0] != "0" && value[0] != "1" {
		return invalidNodeURI("invalidParameters")
	}
	if _, a := entry.query["uot"]; a {
		if _, b := entry.query["udp-over-tcp"]; b {
			return invalidNodeURI("invalidParameters")
		}
	}
	if value, present := entry.query["plugin"]; present {
		var err error
		entry.plugin, err = checkSSPlugin(value[0])
		if err != nil {
			return err
		}
	}
	return nil
}
func (entry *checkedNodeURI) checkVShare() error {
	allowed := "security sni fp pcs alpn pbk sid support-x25519mlkem768 type headerType host method path ed eh serviceName packetEncoding encryption allowInsecure"
	if entry.url.Scheme == "vless" {
		allowed += " flow"
	}
	if !allowedNodeQuery(entry.query, allowed) {
		return invalidNodeURI("unsupportedParameters")
	}
	user := entry.url.User.Username()
	if _, present := entry.url.User.Password(); present || !nodeUUID(user) {
		return invalidNodeURI("invalidCredentials")
	}
	// 阻止上游的非标准二次 Base64 host 路径及其包含原文的错误日志。
	if _, decodable := nodeURIBase64(entry.url.Host); entry.url.Scheme == "vless" && decodable {
		return invalidNodeURI("invalidURI")
	}
	if value := entry.query.Get("encryption"); value != "" {
		if entry.url.Scheme == "vless" && value != "none" {
			return invalidNodeURI("unsupportedParameters")
		}
		if entry.url.Scheme == "vmess" && !knownVMessCipher(value) {
			return invalidNodeURI("unsupportedParameters")
		}
	}
	if value := entry.query.Get("packetEncoding"); value != "" && value != "none" && value != "packet" && value != "xudp" {
		return invalidNodeURI("invalidParameters")
	}
	security := entry.query.Get("security")
	if security != "" && security != "none" && security != "tls" && security != "reality" {
		return invalidNodeURI("unsupportedParameters")
	}
	if security != "tls" && security != "reality" {
		for _, key := range strings.Fields("sni fp pcs alpn pbk sid support-x25519mlkem768 allowInsecure flow") {
			if entry.query.Get(key) != "" {
				return invalidNodeURI("invalidParameters")
			}
		}
	}
	if security == "reality" {
		key, ok := nodeURIBase64(entry.query.Get("pbk"))
		if !ok || len(key) != 32 {
			return invalidNodeURI("invalidParameters")
		}
		sid, err := hex.DecodeString(entry.query.Get("sid"))
		if err != nil || len(sid) > 8 {
			return invalidNodeURI("invalidParameters")
		}
	} else {
		for _, key := range strings.Fields("pbk sid support-x25519mlkem768") {
			if entry.query.Get(key) != "" {
				return invalidNodeURI("invalidParameters")
			}
		}
	}
	if value := entry.query.Get("support-x25519mlkem768"); value != "" {
		if _, err := strconv.ParseBool(value); err != nil {
			return invalidNodeURI("invalidParameters")
		}
	}
	if value := entry.query.Get("flow"); value != "" && value != "xtls-rprx-vision" && value != "xtls-rprx-vision-udp443" {
		return invalidNodeURI("unsupportedParameters")
	}
	return entry.checkTransport(false)
}
func (entry *checkedNodeURI) checkTrojan() error {
	if !allowedNodeQuery(entry.query, "allowInsecure sni alpn type path serviceName fp pcs host security") {
		return invalidNodeURI("unsupportedParameters")
	}
	if _, present := entry.url.User.Password(); present || entry.url.User.Username() == "" {
		return invalidNodeURI("invalidCredentials")
	}
	if value := entry.query.Get("security"); value != "" && value != "tls" {
		return invalidNodeURI("unsupportedParameters")
	}
	return entry.checkTransport(true)
}
func nodeUUID(text string) bool {
	if len(text) != 36 || text[8] != '-' || text[13] != '-' || text[18] != '-' || text[23] != '-' {
		return false
	}
	_, err := hex.DecodeString(strings.ReplaceAll(text, "-", ""))
	return err == nil
}
