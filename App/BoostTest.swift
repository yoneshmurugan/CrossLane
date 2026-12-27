import Foundation
import CrosslaneCore

struct BoostResult: Equatable, Sendable {
    let preferWiFiMBps: Double
    let preferPhoneMBps: Double
    let balancedMBps: Double

    var summary: String {
        String(
            format: "Prefer Wi-Fi %.2f MB/s; Prefer Phone %.2f MB/s; Balanced %.2f MB/s. Sequential averages include connection setup; these are not isolated single-link measurements.",
            preferWiFiMBps,
            preferPhoneMBps,
            balancedMBps
        )
    }
}

enum BoostTestError: LocalizedError, Sendable {
    case invalidConfiguration
    case dataCapExceeded
    case invalidResponse
    case noData

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration:
            return "Boost Test needs 1–32 flows, at least 1 KiB per flow, and a finite timeout over one second and at most 3600 seconds."
        case .dataCapExceeded:
            return "The requested or received Boost Test data would exceed its cap."
        case .invalidResponse:
            return "The test endpoint returned an unexpected HTTP status or byte count."
        case .noData:
            return "The test endpoint returned no measurable data."
        }
    }
}

private final class MeasurementBox: @unchecked Sendable {
    private let lock = NSLock()
    private var totalBytes: UInt64 = 0

    func add(_ count: Int) {
        guard count > 0 else { return }
        lock.lock()
        totalBytes = totalBytes.saturatingAdd(UInt64(count))
        lock.unlock()
    }

    var bytes: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return totalBytes
    }
}

private final class DataBudget: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: UInt64

    init(bytes: UInt64) {
        remaining = bytes
    }

    func consume(_ count: Int) throws {
        guard count >= 0 else { throw BoostTestError.invalidResponse }
        let amount = UInt64(count)
        lock.lock(); defer { lock.unlock() }
        guard amount <= remaining else { throw BoostTestError.dataCapExceeded }
        remaining -= amount
    }
}

actor BoostTestRunner {
    func run(
        baseConfig: Config,
        proxy: ProxyController,
        flows: Int = 8,
        bytesPerFlow: Int = 1_000_000,
        timeout: TimeInterval = 20,
        dataCapBytes: UInt64 = 100_000_000
    ) async throws -> BoostResult {
        guard flows >= 1 && flows <= 32,
              bytesPerFlow >= 1024,
              timeout.isFinite && timeout > 1 && timeout <= 3_600 else {
            throw BoostTestError.invalidConfiguration
        }
        let (phaseBytes, phaseOverflow) = UInt64(bytesPerFlow).multipliedReportingOverflow(by: UInt64(flows))
        let (estimated, estimateOverflow) = phaseBytes.multipliedReportingOverflow(by: 3)
        guard !phaseOverflow && !estimateOverflow && estimated <= dataCapBytes else {
            throw BoostTestError.dataCapExceeded
        }
        let budget = DataBudget(bytes: dataCapBytes)

        // Only runtime IPC is changed.  The manager's persisted config remains
        // the user's mode if the host is killed during a test.  Preference modes
        // are biases: established flows are not migrated between links.
        do {
            var wifi = baseConfig
            wifi.mode = .preferWiFi
            try await proxy.setRuntimeConfig(wifi)
            let wifiSpeed = try await measure(
                flows: flows,
                bytesPerFlow: bytesPerFlow,
                timeout: timeout,
                budget: budget
            )

            var phone = baseConfig
            phone.mode = .preferPhone
            try await proxy.setRuntimeConfig(phone)
            let phoneSpeed = try await measure(
                flows: flows,
                bytesPerFlow: bytesPerFlow,
                timeout: timeout,
                budget: budget
            )

            var balanced = baseConfig
            balanced.mode = .balanced
            try await proxy.setRuntimeConfig(balanced)
            let balancedSpeed = try await measure(
                flows: flows,
                bytesPerFlow: bytesPerFlow,
                timeout: timeout,
                budget: budget
            )

            try await restoreConfiguration(baseConfig, proxy: proxy)
            return BoostResult(
                preferWiFiMBps: wifiSpeed / 1_000_000,
                preferPhoneMBps: phoneSpeed / 1_000_000,
                balancedMBps: balancedSpeed / 1_000_000
            )
        } catch {
            // Restoration must still run when the measurement task was cancelled.
            try? await restoreConfiguration(baseConfig, proxy: proxy)
            throw error
        }
    }

    private func measure(
        flows: Int,
        bytesPerFlow: Int,
        timeout: TimeInterval,
        budget: DataBudget
    ) async throws -> Double {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        guard let url = URL(string: "https://speed.cloudflare.com/__down?bytes=\(bytesPerFlow)") else {
            throw BoostTestError.invalidConfiguration
        }
        let box = MeasurementBox()
        // System uptime is monotonic; a wall-clock correction must not create a
        // negative or inflated Boost measurement.
        let start = ProcessInfo.processInfo.systemUptime

        try await withTimeout(seconds: timeout) {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<flows {
                    group.addTask {
                        let (bytes, response) = try await session.bytes(from: url)
                        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                            throw BoostTestError.invalidResponse
                        }
                        // URLSession.AsyncBytes yields UInt8 values, not Data
                        // chunks. Check every byte against the flow limit, but
                        // take the shared accounting locks in bounded batches.
                        let accountingBatchBytes = 64 * 1024
                        var received = 0
                        var pendingAccounting = 0
                        for try await _ in bytes {
                            guard received < bytesPerFlow else {
                                throw BoostTestError.invalidResponse
                            }
                            received += 1
                            pendingAccounting += 1
                            if pendingAccounting == accountingBatchBytes {
                                try budget.consume(pendingAccounting)
                                box.add(pendingAccounting)
                                pendingAccounting = 0
                            }
                        }
                        guard received == bytesPerFlow else {
                            throw BoostTestError.invalidResponse
                        }
                        if pendingAccounting > 0 {
                            try budget.consume(pendingAccounting)
                            box.add(pendingAccounting)
                        }
                    }
                }
                // Observing each result immediately preserves the first real
                // failure and cancels/drains siblings instead of sleeping through it.
                for try await _ in group {}
            }
        }

        let elapsed = ProcessInfo.processInfo.systemUptime - start
        let total = box.bytes
        guard total > 0, elapsed.isFinite && elapsed > 0 else { throw BoostTestError.noData }
        return Double(total) / elapsed
    }
}

private func restoreConfiguration(_ config: Config, proxy: ProxyController) async throws {
    // A detached child is awaited here, so its lifetime remains scoped to this
    // call while cancellation of the test cannot skip the restoration request.
    _ = try await Task.detached {
        try await proxy.setRuntimeConfig(config)
    }.value
}

private extension UInt64 {
    func saturatingAdd(_ other: UInt64) -> UInt64 {
        let result = addingReportingOverflow(other)
        return result.overflow ? UInt64.max : result.partialValue
    }
}
