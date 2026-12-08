import Foundation

public enum RevisionDecision: Equatable, Sendable {
    case unchanged
    case acceptRemote
    case keepLocal
    case preserveBoth
    case differentProfiles

    // 不比较设备时间；只有直接父子版本才能安全前进，分叉或未知祖先保留两份。
    public static func compare(local: ProfileRevision, remote: ProfileRevision) -> Self {
        guard local.profileID == remote.profileID else { return .differentProfiles }
        if local.revisionID == remote.revisionID {
            return local == remote ? .unchanged : .preserveBoth
        }
        if remote.parentRevisionID == local.revisionID { return .acceptRemote }
        if local.parentRevisionID == remote.revisionID { return .keepLocal }
        return .preserveBoth
    }
}
