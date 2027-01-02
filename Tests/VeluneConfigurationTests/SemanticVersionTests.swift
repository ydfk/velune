import Foundation
import Testing
@testable import VeluneConfiguration

struct SemanticVersionTests {
    @Test func parsesPlatformPrefixedAndPlainVersions() {
        #expect(SemanticVersion(parsing: "0.1.0") == SemanticVersion(major: 0, minor: 1, patch: 0))
        #expect(SemanticVersion(parsing: "v1.2.3") == SemanticVersion(major: 1, minor: 2, patch: 3))
        #expect(SemanticVersion(parsing: "ios-v1.10.2") == SemanticVersion(major: 1, minor: 10, patch: 2))
        #expect(SemanticVersion(parsing: "macos-v2.0.0-beta.1") == SemanticVersion(major: 2, minor: 0, patch: 0, prerelease: ["beta", "1"]))
        #expect(SemanticVersion(parsing: "macos-appcast") == nil)
        #expect(SemanticVersion(parsing: "1.2") == nil)
    }

    @Test func ordersVersionsAndPrereleases() {
        let v100Beta = SemanticVersion(parsing: "ios-v1.0.0-beta.1")!
        let v100Beta2 = SemanticVersion(parsing: "ios-v1.0.0-beta.2")!
        let v100 = SemanticVersion(parsing: "ios-v1.0.0")!
        let v101 = SemanticVersion(parsing: "ios-v1.0.1")!
        #expect(v100Beta < v100Beta2)
        #expect(v100Beta2 < v100)
        #expect(v100 < v101)
    }

    @Test func evaluatorIsolatesIOSReleasesFromMacOS() {
        let baseURL = URL(string: "https://github.com/ydfk/velune/releases")!
        let releases = [
            GitHubReleaseSummary(tagName: "macos-appcast", name: "Appcast", htmlURL: baseURL),
            GitHubReleaseSummary(tagName: "macos-v9.9.9", name: "Mac 9.9.9", htmlURL: baseURL),
            GitHubReleaseSummary(tagName: "ios-v0.3.0-beta.1", name: "iOS beta", htmlURL: baseURL, prerelease: true),
            GitHubReleaseSummary(tagName: "ios-v0.4.0", name: "iOS draft", htmlURL: baseURL, draft: true),
            GitHubReleaseSummary(tagName: "ios-v0.2.1", name: "iOS 0.2.1", htmlURL: baseURL),
            GitHubReleaseSummary(tagName: "ios-v0.1.9", name: "iOS 0.1.9", htmlURL: baseURL)
        ]

        let newer = ReleaseUpdateEvaluator.latestIOSRelease(from: releases, currentVersion: "0.2.0")
        #expect(newer.latest?.tagName == "ios-v0.2.1")
        #expect(newer.hasUpdate == true)

        let same = ReleaseUpdateEvaluator.latestIOSRelease(from: releases, currentVersion: "0.2.1")
        #expect(same.latest?.tagName == "ios-v0.2.1")
        #expect(same.hasUpdate == false)

        let ahead = ReleaseUpdateEvaluator.latestIOSRelease(from: releases, currentVersion: "0.3.0")
        #expect(ahead.latest?.tagName == "ios-v0.2.1")
        #expect(ahead.hasUpdate == false)
    }

    @Test func evaluatorFindsLatestIOSReleaseBeyondTwentyMacReleases() {
        let baseURL = URL(string: "https://github.com/ydfk/velune/releases")!
        var releases = (1...25).map { index in
            GitHubReleaseSummary(tagName: "macos-v1.0.\(index)", name: "Mac 1.0.\(index)", htmlURL: baseURL)
        }
        releases.append(GitHubReleaseSummary(tagName: "ios-v0.2.0", name: "iOS 0.2.0", htmlURL: baseURL))
        releases.append(GitHubReleaseSummary(tagName: "ios-v0.2.3", name: "iOS 0.2.3", htmlURL: baseURL))

        let result = ReleaseUpdateEvaluator.latestIOSRelease(from: releases, currentVersion: "0.2.1")
        #expect(result.latest?.tagName == "ios-v0.2.3")
        #expect(result.hasUpdate == true)
    }
}
