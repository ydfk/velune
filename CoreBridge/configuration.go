package corebridge

import (
	"bytes"
	"errors"
	"io"
	"path/filepath"

	"github.com/metacubex/mihomo/component/ca"
	"github.com/metacubex/mihomo/component/process"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
	"github.com/metacubex/mihomo/log"
	"go.yaml.in/yaml/v3"
)

const MaxConfigurationSize = 4 * 1024 * 1024

var ErrConfiguration = errors.New("configuration invalid")
var ErrConfigurationLimit = errors.New("configuration exceeds resource limits")
var ErrGeodataRequired = errors.New("geodata requires explicit resource preparation")
var ErrProviderPrototype = errors.New("provider resources require the resource preparation stage")

// 检查展开后的 YAML 成本，保留常见锚点用法，同时拒绝循环和过度展开。
func checkYAML(root *yaml.Node) error {
	budget := 100000
	var visit func(*yaml.Node, int) error
	visit = func(node *yaml.Node, depth int) error {
		budget--
		if budget < 0 || depth > 64 {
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
	raw, err := config.UnmarshalRawConfig(content)
	geoSettingsMutex.RUnlock()
	if err != nil {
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

func prepareConfiguration(content []byte, directory, outboundInterface string) (*config.Config, *geoScope, []string, error) {
	if !filepath.IsAbs(directory) {
		return nil, nil, nil, ErrConfiguration
	}
	raw, err := readRawConfiguration(content)
	if err != nil {
		return nil, nil, nil, err
	}
	// 资源准备后转换为内嵌载荷，校验过程不触发 provider 下载。
	if err := requirePreparedProviders(raw); err != nil {
		return nil, nil, nil, err
	}
	if len(raw.Listeners) != 0 || len(raw.Tunnels) != 0 || raw.IPTables.Enable {
		return nil, nil, nil, errors.New("additional inbounds are unsupported in Apple packet tunnels")
	}
	changes := []string{"tun: Apple packetFlow manages the virtual interface"}
	if raw.Port != 0 || raw.MixedPort != 0 || raw.SocksPort != 0 || raw.RedirPort != 0 || raw.TProxyPort != 0 {
		changes = append(changes, "inbound ports: disabled inside Packet Tunnel")
	}
	if raw.ExternalController != "" || raw.ExternalControllerTLS != "" || raw.ExternalControllerUnix != "" || raw.ExternalControllerPipe != "" {
		changes = append(changes, "external controller: disabled; use app-extension messages")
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
		changes = append(changes, "dns.listen: disabled; DNS is handled through packetFlow")
	}
	raw.DNS.Listen = ""
	C.SetHomeDir(directory)
	scope, err := prepareGeoScope(content, raw, directory)
	if err != nil {
		return nil, nil, nil, err
	}
	// 作用域在调用者排空解析期间启动的工作之后释放，解析失败也返回所有权。
	// QUIC 代理在解析时捕获证书池，必须先建立本次原文的信任范围。
	ca.ResetCertificate()
	for _, certificate := range raw.TLS.CustomTrustCert {
		if ca.AddCertificate(certificate) != nil {
			return nil, scope, nil, ErrConfiguration
		}
	}
	parsed, err := parseCoreConfiguration(raw)
	if err != nil {
		return nil, scope, nil, ErrConfiguration
	}
	for name, mapping := range raw.RuleProvider {
		var payload []string
		encoded, _ := yaml.Marshal(mapping["payload"])
		if yaml.Unmarshal(encoded, &payload) != nil || parsed.RuleProviders[name].Count() != len(payload) {
			closeConfiguration(parsed)
			return nil, scope, nil, ErrResource
		}
	}
	return parsed, scope, changes, nil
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
