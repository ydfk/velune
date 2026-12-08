package corebridge

import (
	"bytes"
	"errors"
	"io"
	"path/filepath"

	"github.com/metacubex/mihomo/component/process"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/log"
	"go.yaml.in/yaml/v3"
)

const MaxConfigurationSize = 4 * 1024 * 1024

var ErrConfiguration = errors.New("configuration invalid")
var ErrConfigurationLimit = errors.New("configuration exceeds resource limits")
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

// prepareConfiguration 在 coreMu 下运行。原始配置由上层保存，适配不修改原文。
func prepareConfiguration(content []byte, directory, outboundInterface string) (*config.Config, []string, error) {
	if len(content) == 0 {
		return nil, nil, ErrConfiguration
	}
	if len(content) > MaxConfigurationSize {
		return nil, nil, ErrConfigurationLimit
	}
	if !filepath.IsAbs(directory) {
		return nil, nil, ErrConfiguration
	}
	decoder := yaml.NewDecoder(bytes.NewReader(content))
	var node yaml.Node
	if err := decoder.Decode(&node); err != nil {
		return nil, nil, ErrConfiguration
	}
	if len(node.Content) != 1 || node.Content[0].Kind != yaml.MappingNode {
		return nil, nil, ErrConfiguration
	}
	if err := checkYAML(&node); err != nil {
		return nil, nil, err
	}
	var extra yaml.Node
	if err := decoder.Decode(&extra); err != io.EOF {
		return nil, nil, ErrConfiguration
	}

	raw, err := config.UnmarshalRawConfig(content)
	if err != nil {
		return nil, nil, ErrConfiguration
	}
	// 原型先验证内嵌节点；资源下载和事务在后续独立实现，不能静默跳过 provider。
	if len(raw.ProxyProvider) != 0 || len(raw.RuleProvider) != 0 {
		return nil, nil, ErrProviderPrototype
	}
	if len(raw.Listeners) != 0 || len(raw.Tunnels) != 0 || raw.IPTables.Enable {
		return nil, nil, errors.New("additional inbounds are unsupported in Apple packet tunnels")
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
	parsed, err := config.ParseRawConfig(raw)
	if err != nil {
		return nil, nil, ErrConfiguration
	}
	return parsed, changes, nil
}

func init() { log.SetLevel(log.SILENT) }

func closeConfiguration(parsed *config.Config) {
	for _, proxy := range parsed.Proxies {
		_ = proxy.Close()
	}
	for _, provider := range parsed.Providers {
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
