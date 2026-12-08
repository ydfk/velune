import Foundation
import SwiftData

@Model final class StoredNodeCollection {
    @Attribute(.unique) var profileID: UUID
    var payload: Data
    init(profileID: UUID, payload: Data) { self.profileID = profileID; self.payload = payload }
}
