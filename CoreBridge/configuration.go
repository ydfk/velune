package corebridge

import (
	"bytes"
	"errors"
	"io"
	"path/filepath"
	goruntime "runtime"
	"runtime/debug"
	"sort"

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
	if !filepath.IsAbs(directory) {
		return nil, nil, nil, nil, ErrConfiguration
	}
	var inputs geoInputs
	raw, err := decodeConfiguration(content, &inputs)
	if err != nil {
		return nil, nil, nil, nil, err
	}
	stagedRules, err := inputs.stagedRules()
	if err != nil {
		return nil, nil, nil, nil, err
	}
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
	raw.FindProcessMode = process.FindProcessOff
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
	lowMemoryIOS := isRuntime && goruntime.GOOS == "ios"
	scope, err := prepareGeoScope(inputs, raw, directory, lowMemoryIOS)
	if err != nil {
		return nil, nil, nil, nil, err
	}
	inputs = geoInputs{}
	if lowMemoryIOS {
		goruntime.GC()
		debug.FreeOSMemory()
	}
	// 作用域在调用者排空解析期间启动的工作之后释放，解析失败也返回所有权。
	// QUIC 代理在解析时捕获证书池，必须先建立本次原文的信任范围。
	ca.ResetCertificate()
	for _, certificate := range raw.TLS.CustomTrustCert {
		if ca.AddCertificate(certificate) != nil {
			return nil, scope, nil, nil, ErrConfiguration
		}
	}
	declaredGroupOrder := extractDeclaredGroupNames(raw)
	parsed, err := parseCoreConfiguration(raw)
	if err != nil {
		return nil, scope, nil, nil, ErrConfiguration
	}
	stagedByName := stagedRules.byName()
	for name, mapping := range raw.RuleProvider {
		provider := parsed.RuleProviders[name]
		if entry, isStaged := stagedByName[name]; isStaged {
			if provider == nil {
				setLastResourceDiagnostic("validate", "rule", name, "stagedRuleProviderMissing", 0, entry.RuleCount)
				closeConfiguration(parsed)
				return nil, scope, nil, nil, ErrResource
			}
			// config.ParseRawConfig 不会主动调用文件型 provider 的 Initial()，在此显式加载并核对条数。
			if provider.Count() == 0 && entry.RuleCount > 0 {
				if err := provider.Initial(); err != nil {
					setLastResourceDiagnostic("validate", "rule", name, "stagedRuleInitialFailed", 0, entry.RuleCount)
					closeConfiguration(parsed)
					return nil, scope, nil, nil, ErrResource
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
	groupOrder := finalizeGroupOrder(declaredGroupOrder, parsed)
	if lowMemoryIOS {
		goruntime.GC()
		debug.FreeOSMemory()
	}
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
