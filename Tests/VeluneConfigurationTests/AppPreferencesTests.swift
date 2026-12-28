import Foundation
import Testing
@testable import VeluneConfiguration

struct AppPreferencesTests {
    @Test func defaultsMatchClashVergeBaseline() {
        let defaults = AppPreferences.default
        #expect(defaults.appearance == .system)
        #expect(defaults.delayTestURL == "https://www.gstatic.com/generate_204")
        #expect(defaults.delayTestTimeoutMs == 5000)
        #expect(defaults.autoConnectOnLaunch == false)
        #expect(defaults.showMenuBarSpeed == false)
        #expect(defaults.useSystemProxyBypass == true)
        #expect(defaults.systemProxyBypassDomains.contains("localhost"))
        #expect(defaults.systemProxyBypassDomains.contains("192.168.0.0/16"))
        #expect(defaults.systemProxyBypassDomains.contains("<local>"))
        #expect(defaults.tunStack == .mixed)
        #expect(defaults.tunMTU == 9000)
        #expect(defaults.tunStrictRoute == true)
        #expect(defaults.tunEnableMixedPort == true)
    }

    @Test func validatesDelayURLAndClampsTimeout() {
        #expect(AppPreferences.normalizeDelayTestURL("https://cp.cloudflare.com/generate_204") == "https://cp.cloudflare.com/generate_204")
        #expect(AppPreferences.normalizeDelayTestURL("http://www.gstatic.com/generate_204") == "http://www.gstatic.com/generate_204")
        #expect(AppPreferences.normalizeDelayTestURL("ftp://example.com") == nil)
        #expect(AppPreferences.normalizeDelayTestURL("https://user:pass@example.com/204") == nil)
        #expect(AppPreferences.normalizeDelayTestURL("not-a-url") == nil)
        #expect(AppPreferences.clampTimeout(100) == 500)
        #expect(AppPreferences.clampTimeout(60000) == 10000)
        #expect(AppPreferences.clampTimeout(3000) == 3000)
    }

    @Test func parsesAndDeduplicatesBypassDomains() {
        let parsed = AppPreferences.parseBypassDomains("localhost, *.local\n127.0.0.1\nlocalhost\n\n10.0.0.0/8")
        #expect(parsed == ["localhost", "*.local", "127.0.0.1", "10.0.0.0/8"])
    }

    @Test func decodesLegacyAndPersistsAndResets() throws {
        let suiteName = "dev.velune.tests.app-preferences.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let partialJSON = Data("""
        {"appearance":"dark","showMenuBarSpeed":true}
        """.utf8)
        let decoded = try JSONDecoder().decode(AppPreferences.self, from: partialJSON)
        #expect(decoded.appearance == .dark)
        #expect(decoded.showMenuBarSpeed == true)
        #expect(decoded.delayTestURL == AppPreferences.defaultDelayTestURL)
        #expect(decoded.useSystemProxyBypass == true)
        #expect(decoded.tunStack == .mixed)
        #expect(decoded.tunMTU == 9000)

        let custom = AppPreferences(
            appearance: .light,
            delayTestURL: "invalid://url",
            delayTestTimeoutMs: 25000,
            autoConnectOnLaunch: true,
            showMenuBarSpeed: true,
            useSystemProxyBypass: false,
            systemProxyBypassDomains: ["localhost", "localhost", "*.lan"],
            tunStack: .gvisor,
            tunMTU: 100,
            tunStrictRoute: false,
            tunEnableMixedPort: false
        )
        AppPreferencesStore.save(custom, to: defaults)
        let loaded = AppPreferencesStore.load(from: defaults)
        #expect(loaded.appearance == .light)
        #expect(loaded.delayTestURL == AppPreferences.defaultDelayTestURL)
        #expect(loaded.delayTestTimeoutMs == 10000)
        #expect(loaded.autoConnectOnLaunch == true)
        #expect(loaded.showMenuBarSpeed == true)
        #expect(loaded.useSystemProxyBypass == false)
        #expect(loaded.systemProxyBypassDomains == ["localhost", "*.lan"])
        #expect(loaded.tunStack == .gvisor)
        #expect(loaded.tunMTU == 1280)
        #expect(loaded.tunStrictRoute == false)
        #expect(loaded.tunEnableMixedPort == false)

        AppPreferencesStore.reset(in: defaults)
        #expect(AppPreferencesStore.load(from: defaults) == .default)
    }
}
