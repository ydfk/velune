import Foundation
import Testing
@testable import VeluneConfiguration

@Suite struct IOSOTAManifestTests {
    private func makePlistXML(
        bundleID: String = "dev.velune",
        version: String = "0.2.0",
        build: String? = "80",
        packageURL: String = "https://ota.example.com/velune/Velune-0.2.0.ipa",
        notes: String? = "修复若干稳定性问题"
    ) -> Data {
        var extra = ""
        if let build {
            extra += "<key>velune-build-number</key><string>\(build)</string>\n"
        }
        if let notes {
            extra += "<key>velune-release-notes</key><string>\(notes)</string>\n"
        }
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
          <key>items</key>
          <array>
            <dict>
              <key>assets</key>
              <array>
                <dict>
                  <key>kind</key><string>software-package</string>
                  <key>url</key><string>\(packageURL)</string>
                </dict>
              </array>
              <key>metadata</key>
              <dict>
                <key>bundle-identifier</key><string>\(bundleID)</string>
                <key>bundle-version</key><string>\(version)</string>
                <key>kind</key><string>software</string>
                <key>title</key><string>Velune</string>
                \(extra)
              </dict>
            </dict>
          </array>
        </dict>
        </plist>
        """
        return Data(xml.utf8)
    }

    @Test func parsesValidManifestAndComparesVersionAndBuild() throws {
        let data = makePlistXML(version: "0.2.0", build: "80")
        let manifest = try IOSOTAManifestParser.parse(data)
        #expect(manifest.bundleIdentifier == "dev.velune")
        #expect(manifest.version == "0.2.0")
        #expect(manifest.buildNumber == 80)
        #expect(manifest.title == "Velune")
        #expect(manifest.packageURL.absoluteString == "https://ota.example.com/velune/Velune-0.2.0.ipa")
        #expect(manifest.releaseNotes == "修复若干稳定性问题")

        #expect(IOSOTAManifestParser.isNewer(manifest, currentVersion: "0.1.9", currentBuild: "99"))
        #expect(IOSOTAManifestParser.isNewer(manifest, currentVersion: "0.2.0", currentBuild: "79"))
        #expect(!IOSOTAManifestParser.isNewer(manifest, currentVersion: "0.2.0", currentBuild: "80"))
        #expect(!IOSOTAManifestParser.isNewer(manifest, currentVersion: "0.2.1", currentBuild: "1"))
    }

    @Test func rejectsInsecureURLAndBundleMismatch() {
        #expect(throws: IOSOTAManifestError.insecurePackageURL) {
            try IOSOTAManifestParser.parse(makePlistXML(packageURL: "http://ota.example.com/velune.ipa"))
        }
        #expect(throws: IOSOTAManifestError.bundleIdentifierMismatch(expected: "dev.velune", actual: "com.other.app")) {
            try IOSOTAManifestParser.parse(makePlistXML(bundleID: "com.other.app"))
        }
        #expect(throws: IOSOTAManifestError.invalidManifestURL) {
            try IOSOTAManifestParser.parseManifestURL("http://ota.example.com/manifest.plist")
        }
    }

    @Test func buildsPercentEncodedItmsServicesInstallURL() throws {
        let manifestURL = URL(string: "https://ota.example.com/velune/manifest.plist?channel=stable&v=1")!
        let installURL = try IOSOTAManifestParser.installURL(forManifestURL: manifestURL)
        #expect(installURL.scheme == "itms-services")
        #expect(installURL.absoluteString.hasPrefix("itms-services://?action=download-manifest&url=https%3A%2F%2F"))
        #expect(installURL.absoluteString.contains("%3Fchannel%3Dstable%26v%3D1"))
    }

    @Test func privateFeedRequiresMatchingProjectVersionAndPort() throws {
        let base = "https://updates.example.com:18443/demo/ios/"
        let feed = try IOSOTAManifestParser.parseManifestURL(base + "manifest.plist")
        let package = base + "releases/0.2.0-80/Velune-0.2.0-iOS-arm64-adhoc.ipa"
        let parsed = try IOSOTAManifestParser.parse(makePlistXML(packageURL: package))
        #expect(IOSOTAManifestParser.matchesPrivateFeed(parsed, at: feed))
        #expect(try IOSOTAManifestParser.installURL(forManifestURL: feed).absoluteString.contains("%3A18443"))
        for part in ["demo", "18443", "0.2.0-80", "example.com"] {
            let url = package.replacingOccurrences(of: part, with: part == "18443" ? "443" : "other")
            let candidate = try IOSOTAManifestParser.parse(makePlistXML(packageURL: url))
            #expect(!IOSOTAManifestParser.matchesPrivateFeed(candidate, at: feed))
        }
    }
}
