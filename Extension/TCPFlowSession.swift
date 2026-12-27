import Foundation
import NetworkExtension
import CrosslaneCore

final class TCPFlowSession: @unchecked Sendable {
    let id: UUID
    private let flow: NEAppProxyTCPFlow
    private let context: FlowContext
    private let scheduler: Scheduler
    private let connector: any Connector
    private let onFinish: (TCPFlowSession) -> Void
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var adapter: NEAppProxyTCPFlowAdapter?
    private var remote: (any ByteStream)?
    private var reservation: Reservation?
    private var finished = false

    private struct Cleanup {
        let task: Task<Void, Never>?
        let adapter: NEAppProxyTCPFlowAdapter?
        let remote: (any ByteStream)?
        let reservation: Reservation?
    }

    init(
        flow: NEAppProxyTCPFlow,
        context: FlowContext,
        scheduler: Scheduler,
        connector: any Connector,
        onFinish: @escaping (TCPFlowSession) -> Void
    ) {
        self.id = context.id
        self.flow = flow
        self.context = context
        self.scheduler = scheduler
        self.connector = connector
        self.onFinish = onFinish
    }

    func start() {
        lock.lock()
        guard !finished, task == nil else {
            lock.unlock()
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.run()
        }
        self.task = task
        lock.unlock()
    }

    func cancel() {
        guard let cleanup = takeCleanup() else { return }
        cleanup.task?.cancel()
        flow.closeReadWithError(nil)
        flow.closeWriteWithError(nil)
        Task {
            if let adapter = cleanup.adapter { await adapter.cancel() }
            if let remote = cleanup.remote { await remote.cancel() }
        }
        release(cleanup.reservation)
        onFinish(self)
    }

    private func run() async {
        let adapter = NEAppProxyTCPFlowAdapter(flow: flow)
        lock.lock()
        if finished {
            lock.unlock()
            await adapter.cancel()
            return
        }
        self.adapter = adapter
        lock.unlock()
        defer { finish() }

        // Locals keep the running task's resources available for its own error
        // path even if concurrent cancellation has already taken the properties.
        var activeReservation: Reservation?
        var activeRemote: (any ByteStream)?
        do {
            // Establish outbound first so pre-data failures can use the bounded
            // two-attempt policy before application bytes are delivered.
            let opened = try await FlowOpener(connector: connector, scheduler: scheduler).open(flow: context)
            lock.lock()
            if finished {
                lock.unlock()
                scheduler.flowClosed(opened.reservation)
                await opened.stream.cancel()
                return
            }
            reservation = opened.reservation
            remote = opened.stream
            activeReservation = opened.reservation
            activeRemote = opened.stream
            lock.unlock()

            try await adapter.start()
            let counted = AccountingStream(
                stream: opened.stream,
                scheduler: scheduler,
                reservation: opened.reservation
            )
            try await Pump().run(left: adapter, right: counted)
            await counted.cancel()
            await adapter.cancel()
        } catch {
            scheduler.recordEvent(
                kind: "flowClosed",
                linkID: activeReservation?.linkID,
                detail: "TCP flow ended"
            )
            await adapter.cancel()
            if let activeRemote { await activeRemote.cancel() }
        }
    }

    private func finish() {
        guard let cleanup = takeCleanup() else { return }
        release(cleanup.reservation)
        onFinish(self)
    }

    /// Atomically wins cleanup exactly once and captures every resource that a
    /// concurrent connection attempt may already have published.
    private func takeCleanup() -> Cleanup? {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return nil
        }
        finished = true
        let cleanup = Cleanup(
            task: task,
            adapter: adapter,
            remote: remote,
            reservation: reservation
        )
        task = nil
        adapter = nil
        remote = nil
        reservation = nil
        lock.unlock()
        return cleanup
    }

    private func release(_ reservation: Reservation?) {
        if let reservation { scheduler.flowClosed(reservation) }
    }
}
