import Foundation

public struct PumpConfiguration: Sendable {
    public let bufferSize: Int
    public let idleTimeout: TimeInterval?

    public init(bufferSize: Int = 64 * 1024, idleTimeout: TimeInterval? = 300) {
        self.bufferSize = bufferSize
        self.idleTimeout = idleTimeout
    }
}

public enum PumpError: LocalizedError, Equatable {
    case invalidBufferSize
    case idleTimeout

    public var errorDescription: String? {
        switch self {
        case .invalidBufferSize: return "Pump buffer size must be between 1 and 262144 bytes."
        case .idleTimeout: return "The proxied flow exceeded its idle timeout."
        }
    }
}

/// Bidirectional, bounded pump.  There is one outstanding read and one
/// outstanding write in each direction; no unbounded application queue exists.
public struct Pump: Sendable {
    public let configuration: PumpConfiguration

    public init(configuration: PumpConfiguration = PumpConfiguration()) {
        self.configuration = configuration
    }

    private enum Event {
        case directionFinished
        case idle
    }

    private actor Activity {
        var lastTouch = Date()
        func touch() { lastTouch = Date() }
        func isIdle(timeout: TimeInterval) -> Bool {
            Date().timeIntervalSince(lastTouch) >= timeout
        }
    }

    public func run(left: any ByteStream, right: any ByteStream) async throws {
        guard configuration.bufferSize > 0 && configuration.bufferSize <= 256 * 1024 else {
            throw PumpError.invalidBufferSize
        }
        let activity = Activity()
        do {
            try await withThrowingTaskGroup(of: Event.self) { group in
                group.addTask {
                    try await Self.copy(
                        from: left,
                        to: right,
                        bufferSize: configuration.bufferSize,
                        activity: activity
                    )
                    return .directionFinished
                }
                group.addTask {
                    try await Self.copy(
                        from: right,
                        to: left,
                        bufferSize: configuration.bufferSize,
                        activity: activity
                    )
                    return .directionFinished
                }
                if let idleTimeout = configuration.idleTimeout {
                    group.addTask {
                        try await Self.watchIdle(activity: activity, timeout: idleTimeout)
                        return .idle
                    }
                }

                var finishedDirections = 0
                while let event = try await group.next() {
                    switch event {
                    case .directionFinished:
                        finishedDirections += 1
                        if finishedDirections == 2 {
                            group.cancelAll()
                        }
                    case .idle:
                        group.cancelAll()
                        throw PumpError.idleTimeout
                    }
                    if finishedDirections == 2 { break }
                }
            }
            await left.closeRead()
            await left.closeWrite()
            await right.closeRead()
            await right.closeWrite()
        } catch {
            await left.cancel()
            await right.cancel()
            throw error
        }
    }

    private static func copy(
        from source: any ByteStream,
        to destination: any ByteStream,
        bufferSize: Int,
        activity: Activity
    ) async throws {
        while !Task.isCancelled {
            let data = try await source.read(maximumBytes: bufferSize)
            guard let data else {
                // TCP half-close: propagate EOF in this direction while the
                // reverse direction remains alive.
                await destination.closeWrite()
                return
            }
            if data.isEmpty { continue }
            await activity.touch()
            try await destination.write(data)
            await activity.touch()
        }
        throw CancellationError()
    }

    private static func watchIdle(activity: Activity, timeout: TimeInterval) async throws {
        let interval = min(1, max(0.05, timeout / 4))
        while !Task.isCancelled {
            try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            if await activity.isIdle(timeout: timeout) { return }
        }
        throw CancellationError()
    }
}
