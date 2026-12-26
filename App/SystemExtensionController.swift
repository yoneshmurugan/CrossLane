import Foundation
import SystemExtensions
import Combine

final class SystemExtensionController: NSObject, OSSystemExtensionRequestDelegate, ObservableObject {
    static let extensionIdentifier = "com.yonesh.crosslane.proxy"

    @Published private(set) var status = "Not activated"
    @Published private(set) var needsApproval = false
    private var requests: [OSSystemExtensionRequest] = []

    func activate() {
        needsApproval = false
        status = "Activation requested"
        let request = OSSystemExtensionRequest.activationRequest(
            forExtensionWithIdentifier: Self.extensionIdentifier,
            queue: .main
        )
        request.delegate = self
        requests.append(request)
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func deactivate() {
        status = "Deactivation requested"
        let request = OSSystemExtensionRequest.deactivationRequest(
            forExtensionWithIdentifier: Self.extensionIdentifier,
            queue: .main
        )
        request.delegate = self
        requests.append(request)
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        needsApproval = true
        status = "Approve CrossLane in System Settings → General → Login Items & Extensions"
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        requests.removeAll { $0 === request }
        switch result {
        case .completed:
            needsApproval = false
            status = "Activated"
        case .willCompleteAfterReboot:
            status = "Activation will complete after reboot"
        @unknown default:
            status = "Activation finished with an unknown result"
        }
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        requests.removeAll { $0 === request }
        status = error.localizedDescription
    }

    func request(
        _ request: OSSystemExtensionRequest,
        actionForReplacingExtension existing: OSSystemExtensionProperties,
        withExtension ext: OSSystemExtensionProperties
    ) -> OSSystemExtensionRequest.RequestAction {
        .replace
    }
}
