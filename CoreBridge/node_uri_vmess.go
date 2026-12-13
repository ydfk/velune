package corebridge

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"io"
	"net"
	"net/url"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"
)

// V2RayN JSON 与 AEAD URI 分开检查，拒绝重复键、隐含类型转换和未知扩展。
func checkedVMessJSON(body string) (*checkedNodeURI, error) {
	decoded, ok := nodeURIBase64(body)
	if !ok || !utf8.Valid(decoded) || len(decoded) > MaxNodeURILineSize {
		return nil, invalidNodeURI("invalidEncoding")
	}
	decoder := json.NewDecoder(bytes.NewReader(decoded))
	token, err := decoder.Token()
	if err != nil || token != json.Delim('{') {
		return nil, invalidNodeURI("invalidEncoding")
	}
	raw := map[string]json.RawMessage{}
	for decoder.More() {
		token, err := decoder.Token()
		key, ok := token.(string)
		if err != nil || !ok {
			return nil, invalidNodeURI("invalidEncoding")
		}
		if _, exists := raw[key]; exists {
			return nil, invalidNodeURI("invalidParameters")
		}
		var value json.RawMessage
		if decoder.Decode(&value) != nil {
			return nil, invalidNodeURI("invalidEncoding")
		}
		raw[key] = value
	}
	if token, err = decoder.Token(); err != nil || token != json.Delim('}') {
		return nil, invalidNodeURI("invalidEncoding")
	}
	var extra any
	if decoder.Decode(&extra) != io.EOF {
		return nil, invalidNodeURI("invalidEncoding")
	}
	allowed := url.Values{}
	for key := range raw {
		allowed[key] = []string{""}
	}
	if !allowedNodeQuery(allowed, "v ps add port id aid scy net type host path tls sni alpn fp allowInsecure") {
		return nil, invalidNodeURI("unsupportedParameters")
	}
	fields := map[string]string{}
	for _, key := range strings.Fields("ps add id scy net type host path tls sni alpn fp") {
		if value, present := raw[key]; present {
			var text string
			if json.Unmarshal(value, &text) != nil || bytes.Equal(bytes.TrimSpace(value), []byte("null")) {
				return nil, invalidNodeURI("invalidParameters")
			}
			if key != "ps" && (strings.IndexFunc(text, unicode.IsControl) >= 0 || strings.ContainsRune(text, unicode.ReplacementChar)) {
				return nil, invalidNodeURI("invalidParameters")
			}
			fields[key] = text
		}
	}
	if value, present := raw["v"]; present {
		version, ok := nodeJSONInteger(value)
		if !ok || version != 2 {
			return nil, invalidNodeURI("unsupportedParameters")
		}
	}
	port, ok := nodeJSONInteger(raw["port"])
	if !ok || port < 1 || port > 65535 {
		return nil, invalidNodeURI("invalidPort")
	}
	aid := int64(0)
	if value, present := raw["aid"]; present {
		aid, ok = nodeJSONInteger(value)
		if !ok || aid < 0 || aid > 65535 {
			return nil, invalidNodeURI("invalidParameters")
		}
	}
	if !nodeUUID(fields["id"]) {
		return nil, invalidNodeURI("invalidCredentials")
	}
	host := fields["add"]
	if strings.HasPrefix(host, "[") && strings.HasSuffix(host, "]") && net.ParseIP(host[1:len(host)-1]) != nil {
		host = host[1 : len(host)-1]
	}
	address := net.JoinHostPort(host, strconv.FormatInt(port, 10))
	link, err := url.Parse("vmess://" + fields["id"] + "@" + address)
	if err != nil || host == "" || link.Hostname() != host || link.Port() != strconv.FormatInt(port, 10) || strings.ContainsAny(host, "%/@\\") || strings.IndexFunc(host, func(r rune) bool { return unicode.IsSpace(r) || unicode.IsControl(r) }) >= 0 || (strings.Contains(host, ":") && net.ParseIP(host) == nil) {
		return nil, invalidNodeURI("invalidURI")
	}
	cipher := fields["scy"]
	if cipher == "" {
		cipher = "auto"
	}
	if !knownVMessCipher(cipher) {
		return nil, invalidNodeURI("unsupportedParameters")
	}
	network := fields["net"]
	if network == "" {
		network = "tcp"
	}
	header := fields["type"]
	if header != "" && header != "none" && header != "http" {
		return nil, invalidNodeURI("unsupportedParameters")
	}
	if header == "http" && network != "tcp" {
		return nil, invalidNodeURI("invalidParameters")
	}
	tls := fields["tls"]
	if tls != "" && tls != "none" && tls != "tls" {
		return nil, invalidNodeURI("unsupportedParameters")
	}
	query := url.Values{"type": []string{network}, "headerType": []string{header}}
	if tls == "tls" {
		query.Set("security", "tls")
	}
	for _, key := range []string{"host", "sni", "alpn", "fp"} {
		if fields[key] != "" {
			query.Set(key, fields[key])
		}
	}
	if network == "grpc" {
		query.Set("serviceName", fields["path"])
	} else {
		query.Set("path", fields["path"])
	}
	if tls != "tls" && (fields["sni"] != "" || fields["alpn"] != "" || (fields["fp"] != "" && fields["fp"] != "none")) {
		return nil, invalidNodeURI("invalidParameters")
	}
	if value, present := raw["allowInsecure"]; present {
		var insecure bool
		if json.Unmarshal(value, &insecure) != nil || bytes.Equal(bytes.TrimSpace(value), []byte("null")) {
			var text string
			if json.Unmarshal(value, &text) != nil {
				return nil, invalidNodeURI("invalidParameters")
			}
			insecure, err = strconv.ParseBool(text)
			if err != nil {
				return nil, invalidNodeURI("invalidParameters")
			}
		}
		if insecure && tls != "tls" {
			return nil, invalidNodeURI("invalidParameters")
		}
		if tls == "tls" {
			query.Set("allowInsecure", strconv.FormatBool(insecure))
		}
	}
	entry := &checkedNodeURI{url: link, query: query}
	if err := entry.checkTransport(false); err != nil {
		return nil, err
	}
	if network == "ws" || network == "httpupgrade" {
		path, err := url.Parse(fields["path"])
		if err != nil {
			return nil, invalidNodeURI("invalidParameters")
		}
		parameters, err := url.ParseQuery(path.RawQuery)
		if err != nil {
			return nil, invalidNodeURI("invalidParameters")
		}
		for _, key := range []string{"ed", "eh"} {
			if len(parameters[key]) > 1 {
				return nil, invalidNodeURI("invalidParameters")
			}
		}
		if value := parameters.Get("ed"); value != "" {
			size, err := strconv.Atoi(value)
			if err != nil || size < 0 || size > 65535 {
				return nil, invalidNodeURI("invalidParameters")
			}
		}
		if strings.IndexFunc(parameters.Get("eh"), unicode.IsControl) >= 0 {
			return nil, invalidNodeURI("invalidParameters")
		}
	}
	canonical := map[string]any{"v": "2", "ps": fields["ps"], "add": host, "port": strconv.FormatInt(port, 10), "id": fields["id"], "aid": aid, "scy": cipher, "net": network, "type": header, "tls": tls}
	for _, key := range []string{"host", "path", "sni", "alpn"} {
		if fields[key] != "" {
			canonical[key] = fields[key]
		}
	}
	normalized, err := json.Marshal(canonical)
	if err != nil {
		return nil, invalidNodeURI("invalidEncoding")
	}
	entry.url.Fragment = fields["ps"]
	entry.encoded = "vmess://" + base64.StdEncoding.EncodeToString(normalized)
	return entry, nil
}
func nodeJSONInteger(value json.RawMessage) (int64, bool) {
	var text string
	if len(value) > 0 && value[0] == '"' {
		if json.Unmarshal(value, &text) != nil {
			return 0, false
		}
	} else {
		text = string(value)
	}
	if text == "" || len(text) > 10 || strings.IndexFunc(text, func(r rune) bool { return r < '0' || r > '9' }) >= 0 {
		return 0, false
	}
	number, err := strconv.ParseInt(text, 10, 64)
	return number, err == nil
}
