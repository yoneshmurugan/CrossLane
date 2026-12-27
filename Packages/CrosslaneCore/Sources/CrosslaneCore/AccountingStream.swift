import Foundation

/// Adds aggregate per-flow byte accounting without inspecting payload content.
public final class AccountingStream: ByteStream, @unchecked Sendable {
    private let stream: any ByteStream
    private let scheduler: Scheduler
    private let reservation: Reservation
    private let enabled: Bool

    public init(stream: any ByteStream, scheduler: Scheduler, reservation: Reservation, enabled: Bool = true) {
        self.stream = stream
        self.scheduler = scheduler
        self.reservation = reservation
        self.enabled = enabled
    }

    public func start() async throws { try await stream.start() }

    public func read(maximumBytes: Int) async throws -> Data? {
        let data = try await stream.read(maximumBytes: maximumBytes)
        if enabled, let data { scheduler.recordBytes(reservation, bytes: data.count) }
        return data
    }

    public func write(_ data: Data) async throws {
        try await stream.write(data)
        if enabled { scheduler.recordBytes(reservation, bytes: data.count) }
    }

    public func closeRead() async { await stream.closeRead() }
    public func closeWrite() async { await stream.closeWrite() }
    public func cancel() async { await stream.cancel() }
}
