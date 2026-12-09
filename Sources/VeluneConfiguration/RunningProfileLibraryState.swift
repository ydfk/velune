import Foundation

// 比较资料库与实际运行快照的源版本，不把所选配置或编译快照 UUID 当作源版本。
public enum RunningProfileLibraryState: Equatable, Sendable {
    case unchanged
    case updated(profileID: UUID, name: String)
    case removed(profileID: UUID)

    public static func evaluate(profileID: UUID?, sourceRevisionID: UUID?, profiles: [ProfileRecord], libraryAvailable: Bool = true) -> Self {
        guard libraryAvailable else { return .unchanged }
        guard let profileID else { return .unchanged }
        guard let profile = profiles.first(where: { $0.id == profileID }) else { return .removed(profileID: profileID) }
        guard let sourceRevisionID, profile.revisionID != sourceRevisionID else { return .unchanged }
        return .updated(profileID: profileID, name: profile.name)
    }
}
