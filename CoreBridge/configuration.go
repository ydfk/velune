package corebridge

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"path/filepath"
	goruntime "runtime"
	"runtime/debug"
	"sort"
	"strings"
	"time"

	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/component/ca"
	"github.com/metacubex/mihomo/component/process"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
	"github.com/metacubex/mihomo/log"
	"go.yaml.in/yaml/v3"
)

var ErrConfiguration = errors.New("configuration invalid")
var ErrConfigurationLimit = errors.New("configuration exceeds resource limits")
var ErrGeodataRequired = errors.New("geodata requires explicit resource preparation")
var ErrProviderPrototype = errors.New("provider resources require the resource preparation stage")

// 检查展开后的 YAML 成本，保留常见锚点用法，同时拒绝循环和过度展开。
func checkYAML(root *yaml.Node) error {
	budget := 2000000
	var visit func(*yaml.Node, int) error
	visit = func(node *yaml.Node, depth int) error {
		budget--
		if budget < 0 || depth > 64 {
			setLastResourceDiagnostic("yaml", "config", "", "yamlNodeBudgetExceeded", 2000000, 2000000)
			return ErrConfigurationLimit
		}
		if node.Alias != nil {
			return visit(node.Alias, depth+1)
		}
		for _, child := range node.Content {
			if err := visit(child, depth+1); err != nil {
				return err
			}
		}
		return nil
	}
	return visit(root, 0)
}

// 先限制 YAML 成本与文档数量，再交给内核解码。
func readRawConfiguration(content []byte) (*config.RawConfig, error) {
	return decodeConfiguration(content, nil)
}

func decodeConfiguration(content []byte, geo *geoInputs) (*config.RawConfig, error) {
	if len(content) == 0 {
		return nil, ErrConfiguration
	}
	if len(content) > MaxConfigurationSize {
		return nil, ErrConfigurationLimit
	}
	decoder := yaml.NewDecoder(bytes.NewReader(content))
	var node yaml.Node
	if err := decoder.Decode(&node); err != nil {
		return nil, ErrConfiguration
	}
	if len(node.Content) != 1 || node.Content[0].Kind != yaml.MappingNode {
		return nil, ErrConfiguration
	}
	if err := checkYAML(&node); err != nil {
		return nil, err
	}
	var extra yaml.Node
	if err := decoder.Decode(&extra); err != io.EOF {
		return nil, ErrConfiguration
	}

	geoSettingsMutex.RLock()
	raw := config.DefaultRawConfig()
	geoSettingsMutex.RUnlock()
	// 上面已校验单文档、映射类型和别名预算。使用同一棵树解码，避免启动时重复构造 YAML 树。
	if node.Decode(raw) != nil || (geo != nil && node.Decode(geo) != nil) {
		return nil, ErrConfiguration
	}
	// 上游默认值读取进程 Geo 模式；未声明的配置固定采用初始默认 false，避免继承另一份资料。
	var flags struct {
		Mode *bool `yaml:"geodata-mode"`
	}
	if node.Decode(&flags) != nil {
		return nil, ErrConfiguration
	}
	if flags.Mode == nil {
		raw.GeodataMode = false
	}
	return raw, nil
}

// extractDeclaredGroupNames 在交给 Mihomo 解析前快照 YAML proxy-groups 的原始声明顺序，避免上游解析过程原地重排切片。
func extractDeclaredGroupNames(raw *config.RawConfig) []string {
	names := make([]string, 0, len(raw.ProxyGroup))
	seen := make(map[string]bool, len(raw.ProxyGroup))
	for _, mapping := range raw.ProxyGroup {
		name, ok := mapping["name"].(string)
		if !ok || name == "" || seen[name] {
			continue
		}
		names = append(names, name)
		seen[name] = true
	}
	return names
}

func asPositiveInt(value any) (int, bool) {
	switch v := value.(type) {
	case int:
		return v, v > 0
	case int64:
		return int(v), v > 0
	case uint:
		return int(v), v > 0
	case uint64:
		return int(v), v > 0
	case float64:
		return int(v), v > 0
	default:
		return 0, false
	}
}

// applyLowMemoryIOSTuning 收敛 iOS 扩展运行期的并发放大项，避免突发短连接触发 50 MiB Jetsam 杀进程。
func applyLowMemoryIOSTuning(raw *config.RawConfig) []string {
	var changes []string
	raw.FindProcessMode = process.FindProcessOff
	// Mihomo 的 parallelDialContext 在首个 IP 成功后不会取消其余竞速协程，
	// 突发期会把短连接数放大 4~16 倍并撑爆 Go 非堆协程栈内存。
	if raw.TCPConcurrent {
		raw.TCPConcurrent = false
		changes = append(changes, "tcp-concurrent: disabled on iOS low-memory tunnel")
	}
	tuneHealthChecksForLowMemory(raw)
	return changes
}

// tuneHealthChecksForLowMemory 在 iOS 隧道运行态收敛自动测速频率并错峰，避免启动时触发海量并发握手。
func tuneHealthChecksForLowMemory(raw *config.RawConfig) {
	for idx, mapping := range raw.ProxyGroup {
		if mapping == nil {
			continue
		}
		groupType, _ := mapping["type"].(string)
		switch strings.ToLower(strings.TrimSpace(groupType)) {
		case "select":
			// 手动选择组仅移除周期健康检查，保留 url 以便用户手动测速。
			delete(mapping, "interval")
		case "url-test", "fallback", "load-balance":
			mapping["lazy"] = true
			if interval, ok := asPositiveInt(mapping["interval"]); !ok || interval < 600 {
				mapping["interval"] = 600 + (idx%10)*17
			}
		}
	}

	providerNames := make([]string, 0, len(raw.ProxyProvider))
	for name := range raw.ProxyProvider {
		providerNames = append(providerNames, name)
	}
	sort.Strings(providerNames)
	for idx, name := range providerNames {
		mapping := raw.ProxyProvider[name]
		if mapping == nil {
			continue
		}
		hc, ok := mapping["health-check"].(map[string]any)
		if !ok || hc == nil {
			continue
		}
		enabled, _ := hc["enable"].(bool)
		if !enabled {
			continue
		}
		hc["lazy"] = true
		if interval, ok := asPositiveInt(hc["interval"]); !ok || interval < 600 {
			hc["interval"] = 600 + (idx%10)*19
		}
	}
}

// finalizeGroupOrder 按预先快照的 YAML 原始顺序输出有效策略组，未显式列出的内建组（如 GLOBAL）排在末尾。
func finalizeGroupOrder(declared []string, parsed *config.Config) []string {
	order := make([]string, 0, len(declared)+1)
	seen := make(map[string]bool, len(declared)+1)
	for _, name := range declared {
		if seen[name] {
			continue
		}
		if proxy, exists := parsed.Proxies[name]; exists {
			if _, isGroup := proxy.Adapter().(outboundgroup.ProxyGroup); isGroup {
				order = append(order, name)
				seen[name] = true
			}
		}
	}
	var extras []string
	for name, proxy := range parsed.Proxies {
		if seen[name] {
			continue
		}
		if _, isGroup := proxy.Adapter().(outboundgroup.ProxyGroup); isGroup {
			extras = append(extras, name)
		}
	}
	sort.Strings(extras)
	return append(order, extras...)
}

func prepareConfiguration(content []byte, directory, outboundInterface string, local bool, isRuntime bool) (*config.Config, *geoScope, []string, []string, error) {
	return prepareConfigurationTraced(content, directory, outboundInterface, local, isRuntime, nil)
}

// traceFormatHeap 返回脱敏的紧凑 Go 堆与协程摘要（不含任何配置名称或地址）。
func traceFormatHeap() string {
	var m goruntime.MemStats
	goruntime.ReadMemStats(&m)
	var unreleased uint64
	if m.HeapSys > m.HeapReleased {
		unreleased = m.HeapSys - m.HeapReleased
	}
	return fmt.Sprintf("alloc=%.1fM inuse=%.1fM unrel=%.1fM gr=%d",
		float64(m.HeapAlloc)/1048576.0,
		float64(m.HeapInuse)/1048576.0,
		float64(unreleased)/1048576.0,
		goruntime.NumGoroutine(),
	)
}

func emitTrace(trace func(string), msg string) {
	if trace != nil {
		trace(msg)
	}
}

func prepareConfigurationTraced(content []byte, directory, outboundInterface string, local bool, isRuntime bool, trace func(string)) (*config.Config, *geoScope, []string, []string, error) {
	prepareStart := time.Now()
	if !filepath.IsAbs(directory) {
		return nil, nil, nil, nil, ErrConfiguration
	}
	lowMemoryIOS := isRuntime && goruntime.GOOS == "ios"
	emitTrace(trace, fmt.Sprintf("decode_start bytes=%d %s", len(content), traceFormatHeap()))
	decodeStart := time.Now()
	var inputs geoInputs
	raw, err := decodeConfiguration(content, &inputs)
	if err != nil {
		return nil, nil, nil, nil, err
	}
	stagedRules, err := inputs.stagedRules()
	if err != nil {
		return nil, nil, nil, nil, err
	}
	stagedCount := 0
	if stagedRules != nil {
		stagedCount = len(stagedRules.Files)
	}
	emitTrace(trace, fmt.Sprintf("decode_done ms=%d rp=%d staged=%d rules=%d %s",
		time.Since(decodeStart).Milliseconds(), len(raw.RuleProvider), stagedCount, len(raw.Rule), traceFormatHeap()))
	// 资源准备后转换为内嵌载荷或受控暂存规则文件，校验过程不触发 provider 下载。
	if err := requirePreparedProviders(raw, stagedRules); err != nil {
		return nil, nil, nil, nil, err
	}
	if len(raw.Listeners) != 0 || len(raw.Tunnels) != 0 || raw.IPTables.Enable {
		return nil, nil, nil, nil, errors.New("additional inbounds are unsupported in Apple runtime")
	}
	changes := []string{"tun: Apple packetFlow manages the virtual interface"}
	if local {
		changes = []string{"proxy: loopback HTTP and HTTPS CONNECT listener"}
	}
	if raw.Port != 0 || raw.MixedPort != 0 || raw.SocksPort != 0 || raw.RedirPort != 0 || raw.TProxyPort != 0 {
		if local {
			changes = append(changes, "inbound ports: replaced by dynamic loopback listener")
		} else {
			changes = append(changes, "inbound ports: disabled inside Packet Tunnel")
		}
	}
	if raw.ExternalController != "" || raw.ExternalControllerTLS != "" || raw.ExternalControllerUnix != "" || raw.ExternalControllerPipe != "" {
		changes = append(changes, "external controller: disabled; use app-controlled IPC")
	}
	raw.Port, raw.MixedPort, raw.SocksPort, raw.RedirPort, raw.TProxyPort = 0, 0, 0, 0, 0
	raw.ShadowSocksConfig, raw.VmessConfig = "", ""
	raw.ExternalController, raw.ExternalControllerTLS, raw.ExternalControllerUnix, raw.ExternalControllerPipe = "", "", "", ""
	raw.ExternalUI, raw.ExternalUIURL, raw.ExternalUIName, raw.ExternalDohServer = "", "", "", ""
	raw.AllowLan = false
	raw.Tun.Enable = false
	raw.TuicServer.Enable = false
	raw.NTP.Enable = false
	raw.GeoAutoUpdate = false
	raw.Profile.StoreSelected, raw.Profile.StoreFakeIP = false, false
	if lowMemoryIOS {
		changes = append(changes, applyLowMemoryIOSTuning(raw)...)
	}
	raw.Interface = outboundInterface
	raw.LogLevel = log.SILENT
	if raw.DNS.Listen != "" {
		if local {
			changes = append(changes, "dns.listen: disabled in local proxy mode")
		} else {
			changes = append(changes, "dns.listen: disabled; DNS is handled through packetFlow")
		}
	}
	raw.DNS.Listen = ""
	C.SetHomeDir(directory)
	// iOS 隧道运行态跳过已在编译阶段完成的深度反射校验，仍保持流式 SHA-256 与 mmap 打开。
	geoStart := time.Now()
	emitTrace(trace, fmt.Sprintf("geo_start staged=%d %s", stagedCount, traceFormatHeap()))
	scope, err := prepareGeoScopeTraced(inputs, raw, directory, lowMemoryIOS, trace)
	if err != nil {
		return nil, nil, nil, nil, err
	}
	inputs = geoInputs{}
	if lowMemoryIOS {
		goruntime.GC()
		debug.FreeOSMemory()
	}
	emitTrace(trace, fmt.Sprintf("geo_done ms=%d %s", time.Since(geoStart).Milliseconds(), traceFormatHeap()))
	// 作用域在调用者排空解析期间启动的工作之后释放，解析失败也返回所有权。
	// QUIC 代理在解析时捕获证书池，必须先建立本次原文的信任范围。
	ca.ResetCertificate()
	for _, certificate := range raw.TLS.CustomTrustCert {
		if ca.AddCertificate(certificate) != nil {
			return nil, scope, nil, nil, ErrConfiguration
		}
	}
	declaredGroupOrder := extractDeclaredGroupNames(raw)
	parseCoreStart := time.Now()
	emitTrace(trace, fmt.Sprintf("parse_core_start %s", traceFormatHeap()))
	parsed, err := parseCoreConfiguration(raw)
	if err != nil {
		return nil, scope, nil, nil, ErrConfiguration
	}
	if lowMemoryIOS {
		goruntime.GC()
		debug.FreeOSMemory()
	}
	emitTrace(trace, fmt.Sprintf("parse_core_done ms=%d proxies=%d rules=%d rp=%d %s",
		time.Since(parseCoreStart).Milliseconds(), len(parsed.Proxies), len(parsed.Rules), len(parsed.RuleProviders), traceFormatHeap()))
	stagedByName := stagedRules.byName()
	ruleInitStart := time.Now()
	emitTrace(trace, fmt.Sprintf("rule_init_start staged=%d totalRP=%d %s", len(stagedByName), len(raw.RuleProvider), traceFormatHeap()))
	stagedIndex := 0
	var lastGCBytes uint64
	for name, mapping := range raw.RuleProvider {
		provider := parsed.RuleProviders[name]
		if entry, isStaged := stagedByName[name]; isStaged {
			stagedIndex++
			if provider == nil {
				setLastResourceDiagnostic("validate", "rule", name, "stagedRuleProviderMissing", 0, entry.RuleCount)
				closeConfiguration(parsed)
				return nil, scope, nil, nil, ErrResource
			}
			// config.ParseRawConfig 不会主动调用文件型 provider 的 Initial()，在此显式加载并核对条数。
			if provider.Count() == 0 && entry.RuleCount > 0 {
				behavior := normalizedStringField(mapping, "behavior")
				if entry.ByteCount >= 512*1024 || stagedIndex == 1 {
					emitTrace(trace, fmt.Sprintf("rule_init_before i=%d/%d fmt=%s beh=%s bytes=%d rules=%d %s",
						stagedIndex, len(stagedByName), entry.Format, behavior, entry.ByteCount, entry.RuleCount, traceFormatHeap()))
				}
				stepStart := time.Now()
				if err := provider.Initial(); err != nil {
					setLastResourceDiagnostic("validate", "rule", name, "stagedRuleInitialFailed", 0, entry.RuleCount)
					closeConfiguration(parsed)
					return nil, scope, nil, nil, ErrResource
				}
				stepMs := time.Since(stepStart).Milliseconds()
				var stepMem goruntime.MemStats
				goruntime.ReadMemStats(&stepMem)
				shouldTrim := lowMemoryIOS && (entry.ByteCount >= 256*1024 || stagedIndex%6 == 0 || (stepMem.HeapSys > stepMem.HeapReleased && stepMem.HeapSys-stepMem.HeapReleased > 16<<20))
				if shouldTrim {
					goruntime.GC()
					debug.FreeOSMemory()
				}
				heapDelta := stepMem.HeapInuse > lastGCBytes && stepMem.HeapInuse-lastGCBytes >= 2<<20
				if stagedIndex == 1 || stagedIndex == len(stagedByName) || stagedIndex%5 == 0 || entry.ByteCount >= 256*1024 || stepMs >= 100 || heapDelta {
					lastGCBytes = stepMem.HeapInuse
					emitTrace(trace, fmt.Sprintf("rule_init_step i=%d/%d fmt=%s beh=%s bytes=%d rules=%d got=%d ms=%d %s",
						stagedIndex, len(stagedByName), entry.Format, behavior, entry.ByteCount, entry.RuleCount, provider.Count(), stepMs, traceFormatHeap()))
				}
			}
			if entry.RuleCount > 0 && (provider.Count() == 0 || provider.Count() > entry.RuleCount) {
				setLastResourceDiagnostic("validate", "rule", name, "stagedRuleCountMismatch", provider.Count(), entry.RuleCount)
				closeConfiguration(parsed)
				return nil, scope, nil, nil, ErrResource
			}
			continue
		}
		// 不再为核对条数重新编码并解析整份规则集。
		// domain/ipcidr 允许 Mihomo 去重或合并相邻 CIDR；classical 保持严格条数校验以拦截被静默忽略的未知规则。
		count, ok := payloadCount(mapping["payload"])
		behavior := normalizedStringField(mapping, "behavior")
		countInvalid := false
		if behavior == "classical" {
			countInvalid = provider == nil || provider.Count() != count
		} else {
			countInvalid = provider == nil || (count > 0 && (provider.Count() == 0 || provider.Count() > count))
		}
		if !ok || countInvalid {
			actual := 0
			if provider != nil {
				actual = provider.Count()
			}
			setLastResourceDiagnostic("validate", "rule", name, "ruleCountMismatch", actual, count)
			closeConfiguration(parsed)
			return nil, scope, nil, nil, ErrResource
		}
	}
	emitTrace(trace, fmt.Sprintf("rule_init_done ms=%d %s", time.Since(ruleInitStart).Milliseconds(), traceFormatHeap()))
	groupOrder := finalizeGroupOrder(declaredGroupOrder, parsed)
	if lowMemoryIOS {
		goruntime.GC()
		debug.FreeOSMemory()
	}
	emitTrace(trace, fmt.Sprintf("prepare_done ms=%d groups=%d %s", time.Since(prepareStart).Milliseconds(), len(groupOrder), traceFormatHeap()))
	return parsed, scope, changes, groupOrder, nil
}

func init() { log.SetLevel(log.SILENT) }

func closeConfiguration(parsed *config.Config) {
	for _, proxy := range parsed.Proxies {
		_ = proxy.Close()
	}
	for _, provider := range parsed.Providers {
		if provider.VehicleType() == P.Inline {
			for _, proxy := range provider.Proxies() {
				_ = proxy.Close()
			}
		}
		if closer, ok := provider.(io.Closer); ok {
			_ = closer.Close()
		}
	}
	for _, provider := range parsed.RuleProviders {
		if closer, ok := provider.(io.Closer); ok {
			_ = closer.Close()
		}
	}
}
