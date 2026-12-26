import Foundation
import Dispatch
#if canImport(Network)
import Network
#endif

public struct InterfaceDescription: Equatable, Sendable {
    public var name: String
    public var displayName: String
    public var type: String
    public var isUp: Bool
    public var hasIPv4: Bool
    public var hasIPv6: Bool

    public init(name: String, displayName: String = "", type: String = "", isUp: Bool, hasIPv4: Bool, hasIPv6: Bool) {
        self.name = name
        self.displayName = displayName
        self.type = type
        self.isUp = isUp
        self.hasIPv4 = hasIPv4
        self.hasIPv6 = hasIPv6
    }
}

public struct InterfaceRoleDetector: Sendable {
    public init() {}

    /// Returns both role cards, including a down placeholder when a role is
    /// absent.  This makes unplug/replug visible to the UI and scheduler.
    public func links(
        from descriptions: [InterfaceDescription],
        preferredTetherName: String? = nil,
        now: Date = Date()
    ) -> [Link] {
        let sorted = descriptions.sorted { $0.name < $1.name }
        let wifiDescription = sorted.first { description in
            isWiFi(description) && description.isUp && (description.hasIPv4 || description.hasIPv6)
        }
        let tetherDescription = sorted.first { description in
            guard description.name.hasPrefix("en"), !isWiFi(description), description.isUp,
                  description.hasIPv4 else { return false }
            if let preferred = preferredTetherName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !preferred.isEmpty {
                return description.name == preferred
            }
            return isProbablyUSBTether(description)
        }

        let wifi = Link(
            role: .wifi,
            interfaceName: wifiDescription?.name ?? "",
            displayName: wifiDescription?.displayName.isEmpty == false ? wifiDescription!.displayName : "Wi-Fi",
            isUp: wifiDescription != nil,
            supportsIPv4: wifiDescription?.hasIPv4 ?? false,
            supportsIPv6: wifiDescription?.hasIPv6 ?? false,
            now: now
        )
        let tether = Link(
            role: .tether,
            interfaceName: tetherDescription?.name ?? "",
            displayName: tetherDescription?.displayName.isEmpty == false ? tetherDescription?.displayName : "Phone",
            isUp: tetherDescription != nil,
            supportsIPv4: tetherDescription?.hasIPv4 ?? false,
            supportsIPv6: tetherDescription?.hasIPv6 ?? false,
            now: now
        )
        return [wifi, tether]
    }

    public func isWiFi(_ description: InterfaceDescription) -> Bool {
        let type = description.type.lowercased()
        let display = description.displayName.lowercased()
        return type.contains("ieee80211") || type.contains("wifi") || type.contains("wi-fi") ||
            display.contains("wi-fi") || display.contains("wifi") || display.contains("airport")
    }

    public func isProbablyUSBTether(_ description: InterfaceDescription) -> Bool {
        let hardware = "\(description.displayName) \(description.type)".lowercased()
        return ["horndis", "rndis", "usb", "android", "remote ndis"].contains {
            hardware.contains($0)
        }
    }
}

/// Polls the inexpensive interface list and also listens for path changes.
/// No packet payloads or connection contents are observed here.
public final class InterfaceManager: @unchecked Sendable {
    public typealias Enumerator = @Sendable () -> [InterfaceDescription]

    private let queue = DispatchQueue(label: "com.yonesh.crosslane.interfaces")
    private let stateLock = NSLock()
    private let enumerator: Enumerator
    private let detector: InterfaceRoleDetector
    private var timer: DispatchSourceTimer?
    #if canImport(Network)
    private var pathMonitor: NWPathMonitor?
    #endif
    private var running = false
    private var preferredTetherName: String?
    private var latestLinks: [Link] = []

    public var onUpdate: (@Sendable ([Link]) -> Void)?

    public init(
        enumerator: @escaping Enumerator = { SystemInterfaceEnumerator.enumerate() },
        detector: InterfaceRoleDetector = InterfaceRoleDetector()
    ) {
        self.enumerator = enumerator
        self.detector = detector
    }

    public func setPreferredTetherInterface(_ name: String?) {
        queue.async { [weak self] in
            self?.preferredTetherName = name
            self?.refreshLocked()
        }
    }

    public func start() {
        queue.async { [weak self] in
            guard let self, !self.running else { return }
            self.running = true
            self.refreshLocked()

            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 2, repeating: 2)
            timer.setEventHandler { [weak self] in self?.refreshLocked() }
            timer.resume()
            self.timer = timer

            #if canImport(Network)
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] _ in
                self?.queue.async { self?.refreshLocked() }
            }
            monitor.start(queue: self.queue)
            self.pathMonitor = monitor
            #endif
        }
    }

    public func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.running = false
            self.timer?.cancel()
            self.timer = nil
            #if canImport(Network)
            self.pathMonitor?.cancel()
            self.pathMonitor = nil
            #endif
        }
    }

    public func snapshot() -> [Link] {
        stateLock.lock(); defer { stateLock.unlock() }
        return latestLinks
    }

    private func refreshLocked() {
        guard running else { return }
        let links = detector.links(from: enumerator(), preferredTetherName: preferredTetherName)
        stateLock.lock()
        latestLinks = links
        stateLock.unlock()
        onUpdate?(links)
    }
}
