#if canImport(Network)
import Dispatch
import Network

/// Small platform box keeps conditional Network.framework types out of the
/// scheduler's stored-property declarations.  Non-Apple builds use polling.
final class PathMonitorBox: @unchecked Sendable {
    private let monitor = NWPathMonitor()

    func start(queue: DispatchQueue, onUpdate: @escaping @Sendable () -> Void) {
        monitor.pathUpdateHandler = { _ in onUpdate() }
        monitor.start(queue: queue)
    }

    func cancel() {
        monitor.pathUpdateHandler = nil
        monitor.cancel()
    }
}
#else
import Dispatch

final class PathMonitorBox: @unchecked Sendable {
    func start(queue: DispatchQueue, onUpdate: @escaping @Sendable () -> Void) {}
    func cancel() {}
}
#endif
