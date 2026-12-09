import CloudKit
import Foundation
import SwiftData
import Testing
@testable import VeluneConfiguration
@testable import VeluneSync

struct LibraryInboundTests {
    @Test func newDeviceFastForwardAndReplayPreserveLocalSelectionAndAvoidEcho() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let local = try await f.b.importLocal(name: "Device selection", content: f.yaml)
        try await f.b.select(local.id)
        let (profile, first) = try await f.seed()
        #expect(try await f.b.selectedProfileID() == local.id)
        #expect(try await f.b.syncMembership(for: local.id) == nil)
        #expect(try await f.b.pendingSyncChanges().map(\.profileID) == [local.id])
        try await f.a.rename(profile.id, to: "Later")
        let next = try await f.flush(f.a, f.aStore, f.aInbound)
        #expect(next.schemaVersion == 2)
        #expect(next.clock?.relation(to: first.clock!) == .succeeds)
        try await f.receive(next, store: f.bStore, inbound: f.bInbound)
        #expect(try await f.bInbound.applyPending().appliedProfiles == 1)
        #expect(try await f.b.records().first { $0.id == profile.id }?.name == "Later")
        try await f.receive(next, store: f.bStore, inbound: f.bInbound)
        try await f.receive(first, store: f.bStore, inbound: f.bInbound)
        #expect(try await f.bInbound.applyPending().appliedProfiles == 0)
        #expect(try await f.bStore.candidates().count == 1)
        #expect(try await f.b.selectedProfileID() == local.id)
        #expect(try await f.b.syncWorkProfileIDs(f.opened).isEmpty)
    }

    @Test func concurrentEditsConvergeToSameMainAndEditableConflictCopy() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let (profile, _) = try await f.seed()
        try await f.a.rename(profile.id, to: "A edit")
        try await f.b.rename(profile.id, to: "B edit")
        let a = try await f.flush(f.a, f.aStore, f.aInbound), b = try await f.flush(f.b, f.bStore, f.bInbound)
        #expect(a.clock?.relation(to: b.clock!) == .concurrent)
        try await f.receive(b, store: f.aStore, inbound: f.aInbound)
        try await f.receive(a, store: f.bStore, inbound: f.bInbound)
        #expect(try await f.aInbound.applyPending().conflictCopies == 1)
        #expect(try await f.bInbound.applyPending().conflictCopies == 1)
        let ar = try await f.a.records(), br = try await f.b.records()
        #expect(ar.map(\.id) == br.map(\.id)); #expect(ar.map(\.name) == br.map(\.name))
        #expect(ar.count == 2)
        let copy = try #require(ar.first { $0.id != profile.id })
        #expect(copy.source == .local)
        #expect(try await f.a.syncWorkProfileIDs(f.opened).isEmpty)
        try await f.a.rename(copy.id, to: "Recovered edit")
        let recovered = try await f.flush(f.a, f.aStore, f.aInbound)
        try await f.receive(recovered, store: f.bStore, inbound: f.bInbound)
        _ = try await f.bInbound.applyPending()
        #expect(try await f.b.records().first { $0.id == copy.id }?.name == "Recovered edit")
        #expect(try await f.b.records().count == 2)
        #expect(try await f.b.syncWorkProfileIDs(f.opened).isEmpty)
    }

    @Test func concurrentDeletionWinsAndKeepsOfflineEditWithoutResurrection() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let (profile, first) = try await f.seed()
        try await f.b.select(profile.id)
        _ = try await f.a.remove(profile.id)
        try await f.b.rename(profile.id, to: "Offline recovery")
        let deletion = try await f.flush(f.a, f.aStore, f.aInbound), edit = try await f.flush(f.b, f.bStore, f.bInbound)
        try await f.receive(edit, store: f.aStore, inbound: f.aInbound)
        try await f.receive(deletion, store: f.bStore, inbound: f.bInbound)
        _ = try await f.aInbound.applyPending(); _ = try await f.bInbound.applyPending()
        let ar = try await f.a.records(), br = try await f.b.records()
        #expect(ar.count == 1 && br.count == 1 && ar.first?.id != profile.id)
        #expect(ar.map(\.id) == br.map(\.id))
        #expect(try await f.b.selectedProfileID() == nil)
        #expect(try await f.b.syncMembership(for: profile.id)?.acknowledgedTombstone == true)
        try await f.receive(first, store: f.bStore, inbound: f.bInbound)
        #expect(try await f.bInbound.applyPending().appliedProfiles == 0)
        #expect(try await f.b.records().count == 1)
    }

    @Test func localDirtyAndFrozenUploadDeferRemoteUntilActualAcknowledgement() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let (profile, first) = try await f.seed()
        try await f.b.rename(profile.id, to: "Local pending")
        let remote = try f.head(from: first)
        try await f.receive(remote, store: f.bStore, inbound: f.bInbound)
        #expect(try await f.bInbound.applyPending().deferredProfiles == 1)
        _ = try await f.b.prepareSyncExport(for: profile.id, opened: f.opened)
        #expect(try await f.bInbound.applyPending().deferredProfiles == 1)
        #expect(try await f.b.records().first?.name == "Local pending")
        _ = try await f.flush(f.b, f.bStore, f.bInbound)
        #expect(try await f.bInbound.applyPending().conflictCopies == 1)
        #expect(try await f.b.records().count == 2)
    }

    @Test func credentialFailureLeavesOldVersionUsableAndRetryUsesSeparateReference() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let (profile, first) = try await f.seed(subscription: true)
        #expect(f.bSecrets.count == 1)
        let url = URL(string: "https://fixture.invalid/new?token=replacement")!
        let remote = try f.head(from: first, url: url)
        try await f.receive(remote, store: f.bStore, inbound: f.bInbound)
        f.bSecrets.setFailure(true)
        await #expect(throws: ProfileLibraryError.credentialsUnavailable) { try await f.bInbound.applyPending() }
        #expect(try await f.b.records().first?.name == "Initial")
        #expect(try await f.b.content(for: profile.id) == f.yaml)
        #expect(f.bSecrets.count == 1)
        f.bSecrets.setFailure(false)
        #expect(try await f.bInbound.applyPending().appliedProfiles == 1)
        #expect(f.bSecrets.count == 1)
        let synced = try await f.b.currentSyncDocument(for: profile.id)
        #expect(synced.subscriptionURL == url)
        #expect(try await f.b.retryCredentialCleanup())
        let reopened = try ProfileLibrary(root: f.root.appendingPathComponent("b"), secrets: f.bSecrets, fetcher: InboundFetcher(), validator: InboundValidator())
        #expect(try await reopened.currentSyncDocument(for: profile.id).subscriptionURL == url)
    }

    @Test func invalidDescendantCannotPruneValidatedBodyOrAdvanceEventGate() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let (profile, first) = try await f.seed()
        let bad = try f.head(from: first, yaml: Data("invalid".utf8))
        let asset = try CloudRecordCodec.prepare(bad, directory: f.root.appendingPathComponent("assets"))
        let gate = CloudSyncEventGate(store: f.bStore, ingestor: f.bInbound)
        await #expect(throws: ProfileLibraryError.invalidContent) { try await gate.receive(asset.record) }
        #expect(await gate.isHalted)
        #expect(try await f.bStore.candidates().filter { $0.validationState != nil }.map { $0.received.encrypted } == [first])
        #expect(try await f.bInbound.applyPending().appliedProfiles == 0)
        #expect(try await f.b.content(for: profile.id) == f.yaml)
    }

    @Test func sameConcurrentUserContentDoesNotProduceDuplicateCopyAndNextEditObservesBoth() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let (profile, _) = try await f.seed()
        try await f.a.rename(profile.id, to: "Same"); try await f.b.rename(profile.id, to: "Same")
        let a = try await f.flush(f.a, f.aStore, f.aInbound), b = try await f.flush(f.b, f.bStore, f.bInbound)
        try await f.receive(a, store: f.bStore, inbound: f.bInbound)
        #expect(try await f.bInbound.applyPending().conflictCopies == 0)
        try await f.b.rename(profile.id, to: "Next")
        let next = try #require(await f.b.prepareSyncExport(for: profile.id, opened: f.opened))
        #expect(next.encrypted.clock?.relation(to: a.clock!) == .succeeds)
        #expect(next.encrypted.clock?.relation(to: b.clock!) == .succeeds)
        #expect(try await f.b.records().count == 1)
    }
}
