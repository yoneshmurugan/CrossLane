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
            let stream = try await connector.open(
                endpoint: flow.endpoint,
                link: first.link,
                timeout: scheduler.currentConfig.connectTimeoutSeconds
            )
            scheduler.recordConnectSuccess(first)
            return OpenedFlow(stream: stream, reservation: first)
        } catch {
            scheduler.connectFailed(first)
            if Task.isCancelled { throw error }
            // Do not retry the same interface, and do not retry forever.
            let retry = try scheduler.reserve(flow: flow, excluding: [first.linkID])
            do {
                let stream = try await connector.open(
                    endpoint: flow.endpoint,
                    link: retry.link,
                    timeout: scheduler.currentConfig.connectTimeoutSeconds
                )
                scheduler.recordConnectSuccess(retry)
                return OpenedFlow(stream: stream, reservation: retry)
            } catch {
                scheduler.connectFailed(retry)
                throw error
            }
        }
    }
}
