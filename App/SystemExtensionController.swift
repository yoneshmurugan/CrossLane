import Foundation
import SystemExtensions
import Combine

final class SystemExtensionController: NSObject, OSSystemExtensionRequestDelegate, ObservableObject {
    static let extensionIdentifier = "com.yonesh.crosslane.proxy"

    private enum RequestKind: Equatable {
        case activation
        case deactivation

        var name: String {
            switch self {
            case .activation: return "Activation"
            case .deactivation: return "Deactivation"
            }
        }
    }

    @Published private(set) var status = "Not activated"
    @Published private(set) var needsApproval = false
    private var requests: [(request: OSSystemExtensionRequest, kind: RequestKind)] = []

    func activate() {
        submit(.activation)
    }

    func deactivate() {
        submit(.deactivation)
    }

    private func submit(_ kind: RequestKind) {
        needsApproval = false
        status = "\(kind.name) requested"
        let request: OSSystemExtensionRequest
        switch kind {
        case .activation:
            request = OSSystemExtensionRequest.activationRequest(
                forExtensionWithIdentifier: Self.extensionIdentifier,
                queue: .main
            )
        case .deactivation:
            request = OSSystemExtensionRequest.deactivationRequest(
                forExtensionWithIdentifier: Self.extensionIdentifier,
                queue: .main
            )
        }
        request.delegate = self
        requests.append((request, kind))
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        guard let kind = kind(for: request) else { return }
        needsApproval = true
        status = "Approve CrossLane in System Settings → General → Login Items & Extensions to complete \(kind.name.lowercased())."
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        guard let kind = remove(request) else { return }
        needsApproval = false
        switch result {
        case .completed:
            needsApproval = false
            status = kind == .activation ? "Activated" : "Deactivated"
        case .willCompleteAfterReboot:
            status = "\(kind.name) will complete after reboot"
        @unknown default:
            status = "\(kind.name) finished with an unknown result"
        }
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        guard let kind = remove(request) else { return }
        needsApproval = false
        status = "\(kind.name) failed: \(error.localizedDescription)"
    }

    func request(
        _ request: OSSystemExtensionRequest,
        actionForReplacingExtension existing: OSSystemExtensionProperties,
        withExtension ext: OSSystemExtensionProperties
    ) -> OSSystemExtensionRequest.ReplacementAction {
        .replace
    }

    private func kind(for request: OSSystemExtensionRequest) -> RequestKind? {
        requests.first { $0.request === request }?.kind
    }

    private func remove(_ request: OSSystemExtensionRequest) -> RequestKind? {
        guard let index = requests.firstIndex(where: { $0.request === request }) else { return nil }
        return requests.remove(at: index).kind
    }
}
