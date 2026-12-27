import Foundation
import NetworkExtension
import ServiceManagement
import SwiftUI
import CrosslaneCore

/// Task handles are Sendable, but the mutable property that used to hold this
/// one was MainActor-isolated and therefore unavailable to a plain deinit.
/// This immutable box gives both the actor and deinit a synchronized access path.
private final class PollTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    var current: Task<Void, Never>? {
        lock.lock(); defer { lock.unlock() }
        return task
    }

    func set(_ newTask: Task<Void, Never>?) {
        lock.lock()
        task = newTask
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        let oldTask = task
        task = nil
        lock.unlock()
        oldTask?.cancel()
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var config: Config
    @Published var status = ProxyStatus(state: .off)
    @Published var stats = ProxyStats(activeFlows: 0, totalBytes: 0, links: [])
    @Published var speeds: [SpeedSample] = []
    @Published var combinedHistory: [Double] = []
    @Published var errorMessage: String?
    @Published var isBusy = false
    @Published var isBoosting = false
    @Published var boostResult: BoostResult?
    @Published var notificationsEnabled = false
    @Published var launchAtLogin = false

    let proxy = ProxyController()
    let extensionController = SystemExtensionController()
    private let sampler = StatsSampler()
    private let boostRunner = BoostTestRunner()
    private let notifier = LinkNotifier()
    private let defaults = UserDefaults.standard
    private let pollTaskBox = PollTaskBox()
    private var previousLinkState: [String: Bool] = [:]

    init() {
        if let data = defaults.data(forKey: "crosslane.config.json"),
           let decoded = try? Config.decode(from: data) {
            config = decoded
        } else {
            config = Config()
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
        Task { [weak self] in await self?.refresh() }
    }

    deinit {
        pollTaskBox.cancel()
    }

    var isConnected: Bool { status.state == .connected }
    var iconName: String {
        if status.state == .error { return "exclamationmark.triangle" }
        let up = stats.links.filter(\.isUp).count
        if up >= 2 { return "arrow.triangle.merge" }
        if up == 1 { return "wifi" }
        return "network"
    }

    func activateExtension() {
        extensionController.activate()
    }

    func start() async {
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            if notificationsEnabled { _ = await notifier.requestPermission() }
            try await proxy.start(config: config)
            await refresh()
        } catch {
            errorMessage = error.localizedDescription
            status = ProxyStatus(state: .error, links: stats.links, lastError: error.localizedDescription)
        }
    }

    func stop() async {
        isBusy = true
        defer { isBusy = false }
        await proxy.stop()
        status = ProxyStatus(state: .off, links: stats.links)
        await refresh()
    }

    func toggle() {
        Task {
            if isConnected { await stop() } else { await start() }
        }
    }

    func updateConfig(_ newValue: Config) async {
        do {
            let validated = try newValue.validated()
            config = validated
            if let data = try? validated.jsonData() {
                defaults.set(data, forKey: "crosslane.config.json")
            }
            try await proxy.saveConfig(validated)
            await refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func setMode(_ mode: Config.Mode) {
        var updated = config
        updated.mode = mode
        Task { await updateConfig(updated) }
    }

    func setLinkEnabled(_ role: LinkRole, enabled: Bool) {
        var updated = config
        switch role {
        case .wifi: updated.wifiEnabled = enabled
        case .tether: updated.tetherEnabled = enabled
        }
        Task { await updateConfig(updated) }
    }

    func saveLists(apps: String, domains: String, sticky: String, strict: Bool) {
        var updated = config
        updated.excludedApps = Self.list(apps)
        updated.excludedDomains = Self.list(domains)
        updated.stickyDomains = Self.list(sticky)
        updated.strictSessionSafety = strict
        Task { await updateConfig(updated) }
    }

    func setNotificationsEnabled(_ enabled: Bool) {
        Task {
            if enabled {
                notificationsEnabled = await notifier.requestPermission()
                if !notificationsEnabled { errorMessage = "Notifications were not allowed." }
            } else {
                notificationsEnabled = false
            }
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            launchAtLogin = enabled
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func removeConfiguration() async {
        do {
            try await proxy.removeConfiguration()
            status = ProxyStatus(state: .off, links: stats.links)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func runBoostTest() async {
        let available = stats.links.filter { $0.isUp && $0.userEnabled }
        guard available.count >= 2 else {
            errorMessage = "Only one link is available. Connect both Wi-Fi and the phone before running Boost Test."
            return
        }
        isBoosting = true
        errorMessage = nil
        defer { isBoosting = false }
        do {
            boostResult = try await boostRunner.run(baseConfig: config, proxy: proxy)
            await refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func startPolling() {
        guard pollTaskBox.current == nil else { return }
        let task = Task { [weak self] in
            while !Task.isCancelled {
                if let model = self {
                    await model.refresh()
                }
                // The strong `model` reference ends before this sleep.  Do not
                // leave an unstructured task running after its model is gone.
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard self != nil else { return }
            }
        }
        pollTaskBox.set(task)
    }

    func stopPolling() {
        pollTaskBox.cancel()
    }

    func refresh() async {
        let connection = await proxy.connectionStatus()
        if connection == .connected {
            do {
                let statusResponse = try await proxy.send(IPCRequest(action: .getStatus))
                if let newStatus = statusResponse.status { status = newStatus }
                let statsResponse = try await proxy.send(IPCRequest(action: .getStats))
                if let newStats = statsResponse.stats {
                    stats = newStats
                    updateSpeeds(newStats.links)
                }
            } catch {
                // A transitioning extension can briefly reject IPC.  Keep the
                // last truthful state and expose the error instead of pretending
                // that the toggle succeeded.
                errorMessage = error.localizedDescription
            }
        } else {
            status = ProxyStatus(state: Self.runState(for: connection), links: stats.links)
            let links = InterfaceRoleDetector().links(
                from: SystemInterfaceEnumerator.enumerate(),
                preferredTetherName: config.tetherInterfaceName
            ).map(\.snapshot)
            stats = ProxyStats(activeFlows: 0, totalBytes: stats.totalBytes, links: links)
            updateSpeeds(links)
        }
    }

    func speed(for linkID: String) -> SpeedSample? {
        speeds.first { $0.linkID == linkID }
    }

    var diagnosticsText: String {
        let links = stats.links.map {
            "\($0.displayName): \($0.health.rawValue), \($0.activeFlows) flows, \($0.totalBytes) bytes"
        }.joined(separator: "\n")
        let events = stats.events.suffix(200).map {
            "\($0.date) \($0.kind) \($0.linkID ?? "-") \($0.detail)"
        }.joined(separator: "\n")
        return "State: \(status.state.rawValue)\n\(links)\n\nRecent in-memory events:\n\(events)"
    }

    private func updateSpeeds(_ links: [LinkSnapshot]) {
        let newSpeeds = sampler.sample(links: links)
        speeds = newSpeeds
        let combined = newSpeeds.reduce(0) { $0 + $1.downBps }
        combinedHistory.append(combined)
        if combinedHistory.count > 60 { combinedHistory.removeFirst(combinedHistory.count - 60) }
        for link in links {
            let old = previousLinkState[link.id]
            if let old, old != link.isUp, notificationsEnabled {
                notifier.notify(role: link.role, isUp: link.isUp)
            }
            previousLinkState[link.id] = link.isUp
        }
    }

    private static func runState(for status: NEVPNStatus) -> ProxyRunState {
        switch status {
        case .connected: return .connected
        case .connecting, .reasserting: return .starting
        case .disconnecting: return .stopping
        case .invalid, .disconnected: return .off
        @unknown default: return .error
        }
    }

    private static func list(_ text: String) -> [String] {
        text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
}
