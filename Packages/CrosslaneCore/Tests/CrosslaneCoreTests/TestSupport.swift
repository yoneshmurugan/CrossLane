import Foundation
import XCTest
@testable import CrosslaneCore

final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func read() -> Value {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func update(_ body: (inout Value) -> Void) {
        lock.lock(); defer { lock.unlock() }
        body(&value)
    }
}

final class TestStream: ByteStream, @unchecked Sendable {
    typealias ReadHandler = @Sendable (Int) async throws -> Data?
    typealias WriteHandler = @Sendable (Data) async throws -> Void
    typealias SimpleHandler = @Sendable () async -> Void

    private let readHandler: ReadHandler
    private let writeHandler: WriteHandler
    private let startHandler: SimpleHandler?
    private let closeReadHandler: SimpleHandler?
    private let closeWriteHandler: SimpleHandler?
    private let cancelHandler: SimpleHandler?
    private let state = LockedBox<(writes: [Data], closeReads: Int, closeWrites: Int, cancels: Int)>( ([], 0, 0, 0) )

    init(
        readHandler: @escaping ReadHandler = { _ in nil },
        writeHandler: @escaping WriteHandler = { _ in },
        startHandler: SimpleHandler? = nil,
        closeReadHandler: SimpleHandler? = nil,
        closeWriteHandler: SimpleHandler? = nil,
        cancelHandler: SimpleHandler? = nil
    ) {
        self.readHandler = readHandler
        self.writeHandler = writeHandler
        self.startHandler = startHandler
        self.closeReadHandler = closeReadHandler
        self.closeWriteHandler = closeWriteHandler
        self.cancelHandler = cancelHandler
    }

    func start() async throws { await startHandler?() }
    func read(maximumBytes: Int) async throws -> Data? { try await readHandler(maximumBytes) }
    func write(_ data: Data) async throws {
        state.update { $0.writes.append(data) }
        try await writeHandler(data)
    }
    func closeRead() async {
        state.update { $0.closeReads += 1 }
        await closeReadHandler?()
    }
    func closeWrite() async {
        state.update { $0.closeWrites += 1 }
        await closeWriteHandler?()
    }
    func cancel() async {
        state.update { $0.cancels += 1 }
        await cancelHandler?()
    }

    var writes: [Data] { state.read().writes }
    var closeReadCount: Int { state.read().closeReads }
    var closeWriteCount: Int { state.read().closeWrites }
    var cancelCount: Int { state.read().cancels }
}

func testLink(
    _ role: LinkRole,
    name: String? = nil,
    up: Bool = true,
    ipv4: Bool = true,
    ipv6: Bool = false,
    ewma: Double = 0,
    capacity: Double = 1_000,
    active: Int = 0
) -> Link {
    Link(
        role: role,
        interfaceName: name ?? (role == .wifi ? "en-test-wifi" : "en-test-tether"),
        isUp: up,
        supportsIPv4: ipv4,
        supportsIPv6: ipv6,
        activeFlows: active,
        ewmaBps: ewma,
        capacityBps: capacity
    )
}

func testConfig(_ configure: (inout Config) -> Void = { _ in }) -> Config {
    var config = Config(stickyDomains: [])
    configure(&config)
    return config
}

func flow(_ host: String = "example.com", family: AddressFamily = .any) -> FlowContext {
    FlowContext(endpoint: Endpoint(host: host, port: 443, family: family))
}
