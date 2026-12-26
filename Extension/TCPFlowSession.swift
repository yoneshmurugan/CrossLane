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
        task = Task { [weak self] in
            guard let self else { return }
            await self.run()
        }
    }

    func cancel() {
        task?.cancel()
        lock.lock()
        let adapter = adapter
        let remote = remote
        lock.unlock()
        Task {
            if let adapter { await adapter.cancel() }
            if let remote { await remote.cancel() }
        }
    }

    private func run() async {
        let adapter = NEAppProxyTCPFlowAdapter(flow: flow)
        lock.lock()
        self.adapter = adapter
        lock.unlock()
        defer { finish() }

        do {
            // Establish the outbound side first.  The app flow is opened only
            // after the remote is ready, so connect failures can be retried
            // before any application bytes are delivered.
            let opened = try await FlowOpener(connector: connector, scheduler: scheduler).open(flow: context)
            lock.lock()
            reservation = opened.reservation
            remote = opened.stream
            lock.unlock()

            try await adapter.start()
            let counted = AccountingStream(
                stream: opened.stream,
                scheduler: scheduler,
                flowID: context.id
            )
            try await Pump().run(left: adapter, right: counted)
        } catch {
            scheduler.recordEvent(kind: "flowClosed", linkID: reservation?.linkID, detail: "TCP flow ended")
            await adapter.cancel()
            if let remote = remote { await remote.cancel() }
        }
    }

    private func finish() {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let reservation = reservation
        self.reservation = nil
        lock.unlock()
        if let reservation { scheduler.flowClosed(reservation) }
        onFinish(self)
    }
}
