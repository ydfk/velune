import Foundation
import Testing
@testable import VeluneConfiguration

struct CoreSettingsTests {
    @Test func defaultsMatchClashMiAndVergeOverrideBaseline() {
        let defaults = CoreSettings.default
        #expect(defaults.logLevel == .warning)
        #expect(defaults.ipv6 == .disabled)
        #expect(defaults.unifiedDelay == .enabled)
        #expect(defaults.tcpConcurrent == .enabled)
        #expect(defaults.keepAliveIntervalSeconds == 30)
        #expect(defaults.keepAliveIdleSeconds == 600)
        #expect(defaults.globalClientFingerprint == .chrome)
        #expect(defaults.findProcessMode == .off)
        #expect(defaults.geodataMode == .follow)
        #expect(defaults.geodataLoader == .memconservative)
        #expect(defaults.dnsOverrideEnabled == true)
        #expect(defaults.dnsEnhancedMode == .fakeIP)
        #expect(defaults.fakeIPRange == "198.18.0.1/16")
        #expect(defaults.dnsUseHosts == .enabled)
        #expect(defaults.dnsUseSystemHosts == .enabled)
        #expect(defaults.dnsRespectRules == .disabled)
        #expect(defaults.dnsPreferH3 == .disabled)
        #expect(defaults.dnsCacheAlgorithm == .arc)
        #expect(defaults.overrideNameservers == false)
        #expect(CoreSettings.defaultUpstreamNameservers.contains("https://doh.pub/dns-query"))
        #expect(CoreSettings.defaultUpstreamNameservers.contains("https://dns.alidns.com/dns-query"))
        #expect(CoreSettings.defaultUpstreamNameservers.contains("223.5.5.5"))
        #expect(CoreSettings.defaultUpstreamNameservers.contains("119.29.29.29"))
        #expect(defaults.sniffer == .enabled)
        #expect(defaults.snifferForceDNSMapping == .enabled)
        #expect(defaults.snifferParsePureIP == .enabled)
        #expect(defaults.snifferOverrideDestination == .disabled)
        #expect(defaults.snifferHTTP == true)
        #expect(defaults.snifferTLS == true)
        #expect(defaults.snifferQUIC == true)
        #expect(defaults.summaryText == "IPv6 关 · Fake-IP · 嗅探开")
    }

    @Test func decodesLegacySettingsWithoutLosingValues() throws {
        let legacyJSON = Data("""
        {
          "ipv6": "enabled",
          "unifiedDelay": "disabled",
          "tcpConcurrent": "follow",
          "keepAliveIntervalSeconds": 45,
          "dnsEnhancedMode": "redirHost",
          "sniffer": "disabled",
          "snifferOverrideDestination": "enabled"
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(CoreSettings.self, from: legacyJSON)
        #expect(decoded.ipv6 == .enabled)
        #expect(decoded.unifiedDelay == .disabled)
        #expect(decoded.tcpConcurrent == .follow)
        #expect(decoded.keepAliveIntervalSeconds == 45)
        #expect(decoded.dnsEnhancedMode == .redirHost)
        #expect(decoded.sniffer == .disabled)
        #expect(decoded.snifferOverrideDestination == .enabled)
        // 新增字段应自动填充默认值
        #expect(decoded.logLevel == .warning)
        #expect(decoded.globalClientFingerprint == .chrome)
        #expect(decoded.dnsOverrideEnabled == true)
        #expect(decoded.keepAliveIdleSeconds == 600)
        #expect(decoded.geodataLoader == .memconservative)
    }

    @Test func storePersistsClampsAndResets() {
        let suiteName = "dev.velune.tests.core-settings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(CoreSettingsStore.load(from: defaults) == .default)

        var custom = CoreSettings(
            logLevel: .debug,
            ipv6: .enabled,
            unifiedDelay: .disabled,
            tcpConcurrent: .enabled,
            keepAliveIntervalSeconds: 9999,
            keepAliveIdleSeconds: 5,
            globalClientFingerprint: .safari,
            findProcessMode: .strict,
            geodataMode: .mmdb,
            geodataLoader: .standard,
            dnsOverrideEnabled: true,
            dnsEnhancedMode: .redirHost,
            fakeIPRange: "  ",
            overrideNameservers: true,
            nameservers: [" https://doh.pub/dns-query ", "https://doh.pub/dns-query", ""],
            customFakeIPFilter: ["+.example.com", ""],
            sniffer: .disabled,
            snifferOverrideDestination: .enabled
        )
        #expect(custom.keepAliveIntervalSeconds == 600)
        #expect(custom.keepAliveIdleSeconds == 15)
        #expect(custom.fakeIPRange == "198.18.0.1/16")
        #expect(custom.nameservers == ["https://doh.pub/dns-query"])
        #expect(custom.customFakeIPFilter == ["+.example.com"])
        custom.keepAliveIntervalSeconds = -10
        #expect(custom.clampedKeepAliveIntervalSeconds == 0)

        CoreSettingsStore.save(custom, to: defaults)
        let loaded = CoreSettingsStore.load(from: defaults)
        #expect(loaded.logLevel == .debug)
        #expect(loaded.ipv6 == .enabled)
        #expect(loaded.globalClientFingerprint == .safari)
        #expect(loaded.findProcessMode == .strict)
        #expect(loaded.geodataMode == .mmdb)
        #expect(loaded.geodataLoader == .standard)
        #expect(loaded.keepAliveIntervalSeconds == 0)
        #expect(loaded.dnsEnhancedMode == .redirHost)
        #expect(loaded.overrideNameservers == true)
        #expect(loaded.sniffer == .disabled)
        #expect(loaded.digest != CoreSettings.default.digest)
        #expect(loaded.summaryText == "IPv6 开 · Redir-Host · 嗅探关")

        CoreSettingsStore.reset(in: defaults)
        #expect(CoreSettingsStore.load(from: defaults) == .default)
    }

    @Test func cacheInvalidatesWhenCoreSettingsDigestChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let cache = PreparedProfileCache(root: root)
        let profileID = UUID()
        let sourceRev = UUID()
        let source = Data("mode: rule\nrules:\n  - MATCH,DIRECT\n".utf8)
        let yaml = Data("mode: rule\nipv6: false\nrules:\n  - MATCH,DIRECT\n".utf8)
        let report = AdaptationReport(target: .appleTunnel)

        let defaultSettings = CoreSettings.default
        let changedFingerprint = CoreSettings(globalClientFingerprint: .safari)

        _ = try await cache.save(
            profileID: profileID,
            sourceRevisionID: sourceRev,
            source: source,
            yaml: yaml,
            resources: [],
            catalog: nil,
            catalogAvailability: .unavailable,
            target: .appleTunnel,
            adaptationReport: report,
            coreSettingsDigest: defaultSettings.digest
        )

        let hit = await cache.loadRuntimeBuild(
            profileID: profileID,
            sourceRevisionID: sourceRev,
            source: source,
            target: .appleTunnel,
            coreSettingsDigest: defaultSettings.digest
        )
        guard case .hit = hit else {
            Issue.record("预期相同核心设置摘要命中缓存")
            return
        }

        let mismatch = await cache.loadRuntimeBuild(
            profileID: profileID,
            sourceRevisionID: sourceRev,
            source: source,
            target: .appleTunnel,
            coreSettingsDigest: changedFingerprint.digest
        )
        guard case .versionMismatch = mismatch else {
            Issue.record("预期核心设置变更后缓存返回 versionMismatch")
            return
        }
    }
}
