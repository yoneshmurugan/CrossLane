import Foundation

public struct OpenedFlow: Sendable {
    public let stream: any ByteStream
    public let reservation: Reservation

    public init(stream: any ByteStream, reservation: Reservation) {
        self.stream = stream
        self.reservation = reservation
    }
}

/// Shared pre-data connect policy: one attempt, then one attempt on a different
/// eligible link.  Once bytes have flowed, callers must not use this retry
/// policy to migrate a TCP stream.
public struct FlowOpener: Sendable {
    public let connector: any Connector
    public let scheduler: Scheduler

    public init(connector: any Connector, scheduler: Scheduler) {
        self.connector = connector
        self.scheduler = scheduler
    }

    public func open(flow: FlowContext) async throws -> OpenedFlow {
        let first = try scheduler.reserve(flow: flow)
        do {
            return try await attempt(flow: flow, reservation: first)
        } catch {
            if Task.isCancelled { throw error }
            // Do not retry the same interface, and do not retry forever.
            try Task.checkCancellation()
            let retry = try scheduler.reserve(flow: flow, excluding: [first.linkID])
            return try await attempt(flow: flow, reservation: retry)
        }
    }

    /// Owns one reservation until ownership of a live stream is returned.
    /// Connector.open already cancels a stream whose own start fails; this
    /// additional check covers cancellation immediately after a successful start.
    private func attempt(flow: FlowContext, reservation: Reservation) async throws -> OpenedFlow {
        do {
            let stream = try await connector.open(
                endpoint: flow.endpoint,
                link: reservation.link,
                timeout: scheduler.currentConfig.connectTimeoutSeconds
            )
            do {
                try Task.checkCancellation()
            } catch {
                await stream.cancel()
                throw error
            }
            scheduler.recordConnectSuccess(reservation)
            return OpenedFlow(stream: stream, reservation: reservation)
        } catch {
            scheduler.connectFailed(reservation)
            throw error
        }
    }
}
