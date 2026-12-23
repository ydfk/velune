package corebridge

import (
	"encoding/json"
	"net"
	"net/netip"
	"net/url"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/metacubex/mihomo/adapter/outboundgroup"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel"
)

// isAllowedEmojiFormatRune 放行 Emoji 复合序列所需连接符与变体选择符，避免显示时被替换。
func isAllowedEmojiFormatRune(scalar rune) bool {
	return scalar == '\u200D' || scalar == '\uFE0E' || scalar == '\uFE0F'
}

// 主规则为 0，子规则按名称的稳定字节顺序编号；运行期间配置数组不被本界面修改。
func (r *Runtime) ruleNames() []string {
	names := make([]string, 0, len(r.configuration.SubRules))
	for name := range r.configuration.SubRules {
		names = append(names, name)
	}
	sort.Strings(names)
	return append([]string{""}, names...)
}
func rulePreview(value string, truncated *bool) string {
	var output strings.Builder
	for _, scalar := range value {
		if unicode.IsControl(scalar) || (unicode.Is(unicode.Cf, scalar) && !isAllowedEmojiFormatRune(scalar)) || scalar == utf8.RuneError {
			scalar = '\uFFFD'
			*truncated = true
		}
		if output.Len()+utf8.RuneLen(scalar) > 256 {
			*truncated = true
			break
		}
		output.WriteRune(scalar)
	}
	return output.String()
}
func (r *Runtime) ruleScope(id int, names []string) (RuleScopeSummary, []C.Rule, bool) {
	if id < 0 || id >= len(names) {
		return RuleScopeSummary{}, nil, false
	}
	rules := r.configuration.Rules
	if id > 0 {
		rules = r.configuration.SubRules[names[id]]
	}
	value := RuleScopeSummary{ID: id, RuleCount: len(rules)}
	value.Name = rulePreview(names[id], &value.Truncated)
	return value, rules, true
}
func (r *Runtime) ruleScopes(request ControlRequest) ControlReply {
	names := r.ruleNames()
	page := &RuleScopePage{Items: []RuleScopeSummary{}, ScopeTotal: len(names)}
	bytesUsed := 0
	for id, name := range names {
		// 搜索子规则时保留主规则入口，不把没有匹配的子规则说成没有主规则。
		if id != 0 && !matchesControlQuery(name, request.Query) {
			continue
		}
		position := page.Total
		page.Total++
		if position < request.Offset || page.NextOffset != nil {
			continue
		}
		value, _, _ := r.ruleScope(id, names)
		encoded, _ := json.Marshal(value)
		if len(page.Items) == controlLimit(request) || bytesUsed+len(encoded) > 9000 {
			next := request.Offset + len(page.Items)
			page.NextOffset = &next
			continue
		}
		page.Items = append(page.Items, value)
		bytesUsed += len(encoded)
	}
	if request.Offset > page.Total {
		return controlFailure("invalidRequest")
	}
	return ControlReply{RuleScopes: page}
}
func (r *Runtime) rules(request ControlRequest) ControlReply {
	names := r.ruleNames()
	scope, rules, ok := r.ruleScope(request.RuleScope, names)
	if !ok {
		return controlFailure("notFound")
	}
	var regexMatcher *regexp.Regexp
	if request.QueryRegex && request.Query != "" {
		compiled, err := regexp.Compile("(?i)" + request.Query)
		if err != nil {
			return controlFailure("invalidRequest")
		}
		regexMatcher = compiled
	}
	page := &RulePage{Scope: scope, Items: []RuleSummary{}, Mode: tunnel.Mode().String()}
	bytesUsed := 0
	for index, rule := range rules {
		haystack := rule.RuleType().String() + " " + rule.Payload() + " " + rule.Adapter()
		if regexMatcher != nil {
			if !regexMatcher.MatchString(haystack) {
				continue
			}
		} else if !matchesControlQuery(haystack, request.Query) {
			continue
		}
		position := page.Total
		page.Total++
		if position < request.Offset || page.NextOffset != nil {
			continue
		}
		value := RuleSummary{Index: index, Type: rule.RuleType().String()}
		value.Payload = rulePreview(rule.Payload(), &value.Truncated)
		value.Target = rulePreview(rule.Adapter(), &value.Truncated)
		if wrapper, ok := rule.(C.RuleWrapper); ok {
			disabled, hits := wrapper.IsDisabled(), wrapper.HitCount()
			value.Disabled = &disabled
			value.HitCount = &hits
		}
		if rule.RuleType() == C.SubRules {
			id := sort.SearchStrings(names[1:], rule.Adapter()) + 1
			if id < len(names) && names[id] == rule.Adapter() {
				value.SubScopeID = &id
			}
		}
		encoded, _ := json.Marshal(value)
		if len(page.Items) == controlLimit(request) || bytesUsed+len(encoded) > 9000 {
			if len(page.Items) == 0 {
				return controlFailure("tooLarge")
			}
			next := request.Offset + len(page.Items)
			page.NextOffset = &next
			continue
		}
		page.Items = append(page.Items, value)
		bytesUsed += len(encoded)
	}
	if request.Offset > page.Total {
		return controlFailure("invalidRequest")
	}
	return ControlReply{Rules: page}
}
func (r *Runtime) ruleText(request ControlRequest) ControlReply {
	names := r.ruleNames()
	_, rules, ok := r.ruleScope(request.RuleScope, names)
	if !ok {
		return controlFailure("notFound")
	}
	text := names[request.RuleScope]
	if request.RuleField != "scopeName" {
		if request.RuleIndex == nil || *request.RuleIndex >= len(rules) {
			return controlFailure("notFound")
		}
		rule := rules[*request.RuleIndex]
		if request.RuleField == "payload" {
			text = rule.Payload()
		} else {
			text = rule.Adapter()
		}
	}
	start := request.Offset
	if start > len(text) || (start < len(text) && !utf8.RuneStart(text[start])) {
		return controlFailure("invalidRequest")
	}
	end := start + min(1024, len(text)-start)
	for end < len(text) && !utf8.RuneStart(text[end]) {
		end--
	}
	if !utf8.ValidString(text[start:end]) {
		return controlFailure("operationFailed")
	}
	page := &RuleTextPage{ScopeID: request.RuleScope, RuleIndex: request.RuleIndex, Field: request.RuleField, Offset: start, TotalBytes: len(text), Text: text[start:end]}
	if end < len(text) {
		page.NextOffset = &end
	}
	return ControlReply{RuleText: page}
}

func parseRuleMatchMetadata(rawTarget, rawNetwork string) (*C.Metadata, string, bool) {
	trimmed := strings.TrimSpace(rawTarget)
	if trimmed == "" || len(trimmed) > 256 {
		return nil, "", false
	}
	host := trimmed
	port := uint16(443)
	if strings.Contains(host, "://") {
		parsed, err := url.Parse(host)
		if err != nil || parsed.Hostname() == "" {
			return nil, "", false
		}
		host = parsed.Hostname()
		if parsed.Port() != "" {
			value, err := strconv.Atoi(parsed.Port())
			if err != nil || value < 1 || value > 65535 {
				return nil, "", false
			}
			port = uint16(value)
		} else if parsed.Scheme == "http" {
			port = 80
		}
	} else if h, p, err := net.SplitHostPort(host); err == nil && h != "" {
		value, convErr := strconv.Atoi(p)
		if convErr != nil || value < 1 || value > 65535 {
			return nil, "", false
		}
		host = h
		port = uint16(value)
	}
	host = strings.Trim(host, "[]")
	if host == "" {
		return nil, "", false
	}
	network := C.TCP
	if rawNetwork == "udp" {
		network = C.UDP
	}
	metadata := &C.Metadata{
		NetWork: network,
		DstPort: port,
	}
	display := host
	if addr, err := netip.ParseAddr(host); err == nil {
		metadata.DstIP = addr.Unmap()
		display = metadata.DstIP.String()
	} else {
		metadata.Host = strings.TrimSuffix(strings.ToLower(host), ".")
		display = metadata.Host
	}
	return metadata, net.JoinHostPort(display, strconv.Itoa(int(port))), true
}

func (r *Runtime) resolveAdapterChains(adapterName string) []string {
	chains := []string{}
	current := adapterName
	visited := make(map[string]bool, 8)
	for current != "" && len(chains) < 8 && !visited[current] {
		visited[current] = true
		truncated := false
		chains = append(chains, rulePreview(current, &truncated))
		proxy, exists := r.configuration.Proxies[current]
		if !exists {
			break
		}
		group, isGroup := proxy.Adapter().(outboundgroup.ProxyGroup)
		if !isGroup {
			break
		}
		next := group.Now()
		if next == "" || next == current {
			break
		}
		current = next
	}
	return chains
}

func (r *Runtime) matchRule(request ControlRequest) ControlReply {
	metadata, displayTarget, ok := parseRuleMatchMetadata(request.MatchTarget, request.MatchNetwork)
	if !ok {
		return controlFailure("invalidRequest")
	}
	mode := tunnel.Mode().String()
	result := &RuleMatchResult{
		Mode:   mode,
		Target: displayTarget,
		Chains: []string{},
	}
	if mode == "direct" {
		result.Matched = true
		result.RuleType = "DirectMode"
		result.Adapter = "DIRECT"
		result.Chains = []string{"DIRECT"}
		result.Note = "当前为直连模式，全部流量不经过规则分流。"
		return ControlReply{RuleMatch: result}
	}
	if mode == "global" {
		result.Matched = true
		result.RuleType = "GlobalMode"
		result.Adapter = "GLOBAL"
		result.Chains = r.resolveAdapterChains("GLOBAL")
		result.Note = "当前为全局模式，全部流量走 GLOBAL 策略组。"
		return ControlReply{RuleMatch: result}
	}
	names := r.ruleNames()
	helper := C.RuleMatchHelper{
		ResolveIP:   func() {},
		FindProcess: func() {},
	}
	skippedIPRule := false
	visitedScopes := make(map[int]bool, 4)
	var walk func(scopeID int) bool
	walk = func(scopeID int) bool {
		if visitedScopes[scopeID] {
			return false
		}
		visitedScopes[scopeID] = true
		scopeSummary, rules, exists := r.ruleScope(scopeID, names)
		if !exists {
			return false
		}
		for index, rule := range rules {
			if wrapper, isWrapper := rule.(C.RuleWrapper); isWrapper && wrapper.IsDisabled() {
				continue
			}
			rt := rule.RuleType()
			if !metadata.DstIP.IsValid() && (rt == C.GEOIP || rt == C.IPCIDR || rt == C.IPASN || rt == C.IPSuffix) {
				skippedIPRule = true
			}
			matched, adapter := rule.Match(metadata, helper)
			if !matched {
				continue
			}
			if rt == C.SubRules {
				subID := sort.SearchStrings(names[1:], adapter) + 1
				if subID < len(names) && names[subID] == adapter {
					if walk(subID) {
						return true
					}
					continue
				}
			}
			if proxy, exists := r.configuration.Proxies[adapter]; exists {
				if proxy.Type() == C.Pass {
					continue
				}
			}
			truncated := false
			result.Matched = true
			result.ScopeID = scopeSummary.ID
			result.ScopeName = scopeSummary.Name
			result.RuleIndex = index
			result.RuleType = rt.String()
			result.RulePayload = rulePreview(rule.Payload(), &truncated)
			result.Adapter = rulePreview(adapter, &truncated)
			result.Chains = r.resolveAdapterChains(adapter)
			if skippedIPRule {
				result.Note = "测试不发起 DNS 解析，前面的 IP/GeoIP 规则已按未解析跳过。"
			}
			return true
		}
		return false
	}
	_ = walk(0)
	if !result.Matched && skippedIPRule {
		result.Note = "未命中本地域名规则，且测试不发起 DNS 解析，IP/GeoIP 规则已跳过。"
	}
	return ControlReply{RuleMatch: result}
}
