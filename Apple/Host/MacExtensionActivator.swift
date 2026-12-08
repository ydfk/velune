#if os(macOS)
import Foundation
import SystemExtensions

@MainActor final class MacExtensionActivator: NSObject, @preconcurrency OSSystemExtensionRequestDelegate {
    private var pendingRequest: OSSystemExtensionRequest?
    private var continuation: CheckedContinuation<Void, any Error>?
    private var ready = false
    private var awaitingApproval = false

    func activate() async throws {
        if ready { return }
        if awaitingApproval { throw TunnelControlError.extensionApprovalRequired }
        guard pendingRequest == nil else { throw TunnelControlError.busy }
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let request = OSSystemExtensionRequest.activationRequest(
                forExtensionWithIdentifier: TunnelIdentifiers.providerBundleID, queue: .main
            )
            pendingRequest = request
            request.delegate = self
            OSSystemExtensionManager.shared.submitRequest(request)
        }
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        awaitingApproval = true
        complete(.failure(TunnelControlError.extensionApprovalRequired))
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        pendingRequest = nil
        awaitingApproval = false
        ready = result == .completed
        complete(ready ? .success(()) : .failure(TunnelControlError.extensionApprovalRequired))
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: any Error) {
        pendingRequest = nil
        awaitingApproval = false
        complete(.failure(TunnelControlError.preferencesUnavailable))
    }

    func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        .replace
    }

    private func complete(_ result: Result<Void, any Error>) {
        let previous = continuation
        continuation = nil
        previous?.resume(with: result)
    }
}
#endif
