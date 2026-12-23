package corebridge

import (
	"context"
	"encoding/json"
	"errors"
	"net/url"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/common/utils"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel"
)

func controlFailure(code string) ControlReply { return ControlReply{Error: code} }

func validControlName(name string) bool {
	return name != "" && len(name) <= 512 && utf8.ValidString(name) && !strings.ContainsAny(name, "\x00\r\n")
}

func validControlRequest(request ControlRequest) bool {
	if len(request.Query) > 128 || request.Offset < 0 || request.Limit < 0 || request.Limit > 32 {
		return false
	}
	switch request.Command {
	case "ruleScopes":
		return true
	case "rules":
		return request.RuleScope >= 0
	case "ruleMatch":
		return len(strings.TrimSpace(request.MatchTarget)) > 0 && len(request.MatchTarget) <= 256 &&
			(request.MatchNetwork == "" || request.MatchNetwork == "tcp" || request.MatchNetwork == "udp")
	case "ruleText":
		return request.RuleScope >= 0 && ((request.RuleField == "scopeName" && request.RuleIndex == nil) ||
			((request.RuleField == "payload" || request.RuleField == "target") && request.RuleIndex != nil && *request.RuleIndex >= 0))
	case "logs":
		_, ok := logLevel(request.LogLevel)
		return ok && request.LogBefore >= 0
	case "setLogLevel":
		_, ok := logLevel(request.LogLevel)
		return ok && request.LogLevel != ""
	case "clearLogs":
		return true
	case "connections":
		return request.ConnectionCursor == "" || validConnectionID(request.ConnectionCursor)
	case "closeConnection":
		return validConnectionID(request.ConnectionID)
	case "groups", "mode":
		return true
	case "members":
		return validControlName(request.Group)
	case "select", "delay":
		return validControlName(request.Group) && validControlName(request.Node)
	case "setMode":
		_, ok := tunnel.ModeMapping[request.Mode]
		return ok
	default:
		return false
	}
}

func (r *Runtime) Command(request ControlRequest) ControlReply {
	if !validControlRequest(request) {
		return controlFailure("invalidRequest")
	}
	if request.Command == "closeConnection" {
		return r.closeConnection(request)
	}
	if request.Command == "delay" {
		return r.measure(request)
	}
	coreMu.Lock()
	defer coreMu.Unlock()
	if activeRuntime != r {
		return controlFailure("notRunning")
	}
	switch request.Command {
	case "ruleScopes":
		return r.ruleScopes(request)
	case "rules":
		return r.rules(request)
	case "ruleMatch":
		return r.matchRule(request)
	case "ruleText":
		return r.ruleText(request)
	case "logs":
		return ControlReply{Logs: r.logs.page(request)}
	case "setLogLevel":
		return ControlReply{LogSettings: r.logs.setLevel(request.LogLevel)}
	case "clearLogs":
		r.logs.clear()
		return ControlReply{Logs: r.logs.page(ControlRequest{Limit: 16})}
	case "connections":
		return r.connections(request)
	case "groups":
		return r.groups(request)
	case "members":
		return r.members(request)
	case "mode":
		return ControlReply{Mode: tunnel.Mode().String()}
	case "setMode":
		tunnel.SetMode(tunnel.ModeMapping[request.Mode])
		return ControlReply{Mode: tunnel.Mode().String()}
	case "select":
		proxy, exists := r.configuration.Proxies[request.Group]
		if !exists {
			return controlFailure("notFound")
		}
		selector, ok := proxy.Adapter().(*outboundgroup.Selector)
		if !ok {
			return controlFailure("notSelectable")
		}
		if err := selector.Set(request.Node); err != nil {
			return controlFailure("notFound")
		}
		summary := summarizeGroup(selector)
		return ControlReply{Selection: &summary}
	}
	return controlFailure("invalidRequest")
}

func sanitizeIconURL(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" || len(trimmed) > 1024 || !utf8.ValidString(trimmed) || strings.ContainsAny(trimmed, "\x00\r\n") {
		return ""
	}
	parsed, err := url.Parse(trimmed)
	if err != nil || (parsed.Scheme != "http" && parsed.Scheme != "https") || parsed.Hostname() == "" || parsed.User != nil {
		return ""
	}
	return trimmed
}

func summarizeGroup(group outboundgroup.ProxyGroup) GroupSummary {
	return GroupSummary{
		Name: group.Name(), Type: group.Type().String(), Selected: group.Now(),
		Selectable: group.Type() == C.Selector, Hidden: group.Hidden(), MemberCount: len(group.Proxies()),
		Icon: sanitizeIconURL(group.Icon()),
	}
}

func controlLimit(request ControlRequest) int {
	if request.Limit == 0 {
		return 16
	}
	return request.Limit
}

func matchesControlQuery(name, query string) bool {
	return strings.Contains(strings.ToLower(name), strings.ToLower(query))
}

func (r *Runtime) groups(request ControlRequest) ControlReply {
	names := make([]string, 0, len(r.groupOrder))
	for _, name := range r.groupOrder {
		if proxy, ok := r.configuration.Proxies[name]; ok {
			if _, isGroup := proxy.Adapter().(outboundgroup.ProxyGroup); isGroup && matchesControlQuery(name, request.Query) {
				names = append(names, name)
			}
		}
	}
	if request.Offset > len(names) {
		return controlFailure("invalidRequest")
	}
	page := &GroupPage{Items: []GroupSummary{}, Total: len(names)}
	bytesUsed := 0
	index := request.Offset
	for index < len(names) && len(page.Items) < controlLimit(request) {
		group := r.configuration.Proxies[names[index]].Adapter().(outboundgroup.ProxyGroup)
		summary := summarizeGroup(group)
		encoded, _ := json.Marshal(summary)
		if bytesUsed+len(encoded) > 9000 {
			if len(page.Items) == 0 {
				return controlFailure("tooLarge")
			}
			break
		}
		page.Items = append(page.Items, summary)
		bytesUsed += len(encoded)
		index++
	}
	if index < len(names) {
		page.NextOffset = &index
	}
	return ControlReply{Groups: page}
}

func (r *Runtime) group(name string) (outboundgroup.ProxyGroup, bool) {
	proxy, ok := r.configuration.Proxies[name]
	if !ok {
		return nil, false
	}
	group, ok := proxy.Adapter().(outboundgroup.ProxyGroup)
	return group, ok
}

func (r *Runtime) members(request ControlRequest) ControlReply {
	group, ok := r.group(request.Group)
	if !ok {
		return controlFailure("notFound")
	}
	members := []C.Proxy{}
	for _, member := range group.Proxies() {
		if matchesControlQuery(member.Name(), request.Query) {
			members = append(members, member)
		}
	}
	if request.Offset > len(members) {
		return controlFailure("invalidRequest")
	}
	page := &MemberPage{Group: summarizeGroup(group), Items: []MemberSummary{}, Total: len(members)}
	groupBytes, _ := json.Marshal(page.Group)
	bytesUsed := len(groupBytes)
	index := request.Offset
	for index < len(members) && len(page.Items) < controlLimit(request) {
		proxy := members[index]
		_, isGroup := proxy.Adapter().(outboundgroup.ProxyGroup)
		summary := MemberSummary{Name: proxy.Name(), Type: proxy.Type().String(), IsGroup: isGroup, SupportsUDP: proxy.SupportUDP()}
		encoded, _ := json.Marshal(summary)
		if bytesUsed+len(encoded) > 9000 {
			if len(page.Items) == 0 {
				return controlFailure("tooLarge")
			}
			break
		}
		page.Items = append(page.Items, summary)
		bytesUsed += len(encoded)
		index++
	}
	if index < len(members) {
		page.NextOffset = &index
	}
	return ControlReply{Members: page}
}

func (r *Runtime) measure(request ControlRequest) ControlReply {
	target := request.URL
	if target == "" {
		// 默认使用 HTTP 204 减少移动端冷 TLS 握手耗时导致的假超时。
		target = "http://www.gstatic.com/generate_204"
	}
	parsed, err := url.Parse(target)
	if err != nil || len(target) > 4096 || parsed.User != nil || parsed.Hostname() == "" ||
		(parsed.Scheme != "http" && parsed.Scheme != "https") {
		return controlFailure("invalidRequest")
	}
	timeout := request.TimeoutMS
	if timeout == 0 {
		timeout = 5000
	}
	if timeout < 100 || timeout > 10000 {
		return controlFailure("invalidRequest")
	}

	coreMu.Lock()
	if activeRuntime != r {
		coreMu.Unlock()
		return controlFailure("notRunning")
	}
	group, ok := r.group(request.Group)
	if !ok {
		coreMu.Unlock()
		return controlFailure("notFound")
	}
	var proxy C.Proxy
	for _, candidate := range group.Proxies() {
		if candidate.Name() == request.Node {
			proxy = candidate
			break
		}
	}
	if proxy == nil {
		coreMu.Unlock()
		return controlFailure("notFound")
	}
	select {
	case r.controlSlots <- struct{}{}:
	default:
		coreMu.Unlock()
		return controlFailure("busy")
	}
	r.controlJobs.Add(1)
	ctx, cancel := context.WithTimeout(r.controlContext, time.Duration(timeout)*time.Millisecond)
	coreMu.Unlock()
	defer r.controlJobs.Done()
	defer func() { <-r.controlSlots }()
	defer cancel()

	expected, _ := utils.NewUnsignedRanges[uint16]("200-399")
	delay, testErr := proxy.URLTest(ctx, target, expected)
	if r.controlContext.Err() != nil {
		return controlFailure("notRunning")
	}
	if errors.Is(ctx.Err(), context.DeadlineExceeded) {
		return controlFailure("timeout")
	}
	if testErr != nil || !proxy.AliveForTestUrl(target) || delay == 0 {
		return controlFailure("testFailed")
	}
	return ControlReply{Measurement: &Measurement{Node: request.Node, DurationMS: delay}}
}
