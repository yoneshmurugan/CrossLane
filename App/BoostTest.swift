import Foundation
import CrosslaneCore

struct BoostResult: Equatable {
    let wifiMBps: Double
    let phoneMBps: Double
    let balancedMBps: Double

    var bestSingleMBps: Double { max(wifiMBps, phoneMBps) }
    var ratio: Double { bestSingleMBps > 0 ? balancedMBps / bestSingleMBps : 0 }
    var summary: String {
        String(format: "Wi-Fi %.2f + Phone %.2f → Balanced %.2f MB/s (%.2fx best single)", wifiMBps, phoneMBps, balancedMBps, ratio)
    }
}

enum BoostTestError: LocalizedError {
    case invalidConfiguration
    case dataCapExceeded
    case noData

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration: return "Boost Test needs 1–32 flows, at least 1 KiB per flow, and a duration over one second."
        case .dataCapExceeded: return "The requested Boost Test would exceed its data cap."
        case .noData: return "The test endpoint returned no measurable data."
        }
    }
}

private final class MeasurementBox: @unchecked Sendable {
    private let lock = NSLock()
    private var steadyStart: Date?
    private var steadyBytes: UInt64 = 0

    func add(_ count: Int) {
        guard count > 0 else { return }
        lock.lock()
        if steadyStart != nil { steadyBytes += UInt64(count) }
        lock.unlock()
    }

    func beginSteadyState() {
        lock.lock()
        steadyStart = Date()
        steadyBytes = 0
        lock.unlock()
    }

    func bytesPerSecond() -> Double {
        lock.lock(); defer { lock.unlock() }
        guard let steadyStart else { return 0 }
        return Double(steadyBytes) / max(0.001, Date().timeIntervalSince(steadyStart))
    }
}

actor BoostTestRunner {
    func run(
        baseConfig: Config,
        proxy: ProxyController,
        flows: Int = 8,
        bytesPerFlow: Int = 1_000_000,
        duration: TimeInterval = 8,
        dataCapBytes: UInt64 = 100_000_000
    ) async throws -> BoostResult {
        guard flows >= 1 && flows <= 32, bytesPerFlow >= 1024, duration > 1 else {
            throw BoostTestError.invalidConfiguration
        }
        let estimated = UInt64(flows) * UInt64(bytesPerFlow) * 3
        guard estimated <= dataCapBytes else { throw BoostTestError.dataCapExceeded }

        // Only runtime IPC is changed.  The manager's persisted config remains
        // the user's mode if the host is killed during a test.
        do {
            var wifi = baseConfig
            wifi.mode = .preferWiFi
            try await proxy.setRuntimeConfig(wifi)
            let wifiSpeed = try await measure(flows: flows, bytesPerFlow: bytesPerFlow, duration: duration)

            var phone = baseConfig
            phone.mode = .preferPhone
            try await proxy.setRuntimeConfig(phone)
            let phoneSpeed = try await measure(flows: flows, bytesPerFlow: bytesPerFlow, duration: duration)

            var balanced = baseConfig
            balanced.mode = .balanced
            try await proxy.setRuntimeConfig(balanced)
            let balancedSpeed = try await measure(flows: flows, bytesPerFlow: bytesPerFlow, duration: duration)

            try await proxy.setRuntimeConfig(baseConfig)
            return BoostResult(
                wifiMBps: wifiSpeed / 1_000_000,
                phoneMBps: phoneSpeed / 1_000_000,
                balancedMBps: balancedSpeed / 1_000_000
            )
        } catch {
            try? await proxy.setRuntimeConfig(baseConfig)
            throw error
        }
    }

    private func measure(flows: Int, bytesPerFlow: Int, duration: TimeInterval) async throws -> Double {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        guard let url = URL(string: "https://speed.cloudflare.com/__down?bytes=\(bytesPerFlow)") else {
            throw BoostTestError.invalidConfiguration
        }
        let box = MeasurementBox()

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<flows {
                group.addTask {
                    do {
                        let (bytes, response) = try await session.bytes(from: url)
                        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                            throw BoostTestError.noData
                        }
                        var pending = 0
                        for try await _ in bytes {
                            pending += 1
                            if pending >= 64 * 1024 {
                                box.add(pending)
                                pending = 0
                            }
                        }
                        box.add(pending)
                    } catch is CancellationError {
                        return
                    }
                }
            }
            // Skip connection/TLS slow start, then measure a steady window.
            try await Task.sleep(nanoseconds: 1_000_000_000)
            box.beginSteadyState()
            try await Task.sleep(nanoseconds: UInt64((duration - 1) * 1_000_000_000))
            group.cancelAll()
            while let _ = try await group.next() {}
        }
        let result = box.bytesPerSecond()
        guard result > 0 else { throw BoostTestError.noData }
        return result
    }
}
