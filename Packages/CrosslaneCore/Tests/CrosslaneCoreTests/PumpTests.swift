import XCTest
@testable import CrosslaneCore

final class PumpTests: XCTestCase {
    func testP1U11_slowReaderFastWriterHasBoundedOutstandingWrites() async throws {
        let active = LockedBox(0)
        let maximum = LockedBox(0)
        let leftReads = LockedBox(0)
        let left = TestStream { _ in
            let index = leftReads.read()
            leftReads.update { $0 += 1 }
            if index < 20 { return Data(repeating: 0x42, count: 1024) }
            return nil
        }
        let right = TestStream(readHandler: { _ in nil }, writeHandler: { _ in
            active.update { $0 += 1 }
            maximum.update { $0 = max($0, active.read()) }
            try await Task.sleep(nanoseconds: 2_000_000)
            active.update { $0 -= 1 }
        })
        try await Pump(configuration: PumpConfiguration(bufferSize: 1024, idleTimeout: 2)).run(left: left, right: right)
        XCTAssertEqual(maximum.read(), 1, "The pump must not queue unbounded writes")
        XCTAssertEqual(right.writes.count, 20)
    }

    func testP1U12_halfClosePropagatesAndClosesCleanly() async throws {
        let reads = LockedBox(0)
        let left = TestStream { _ in
            let count = reads.read()
            reads.update { $0 += 1 }
            return count == 0 ? Data("hello".utf8) : nil
        }
        let right = TestStream()
        try await Pump(configuration: PumpConfiguration(idleTimeout: 1)).run(left: left, right: right)
        XCTAssertGreaterThanOrEqual(right.closeWriteCount, 1)
        XCTAssertGreaterThanOrEqual(left.closeWriteCount, 1)
        XCTAssertEqual(right.writes.first, Data("hello".utf8))
    }

    func testP1U12_idleTimeoutClosesBothSides() async {
        let left = TestStream { _ in
            try await Task.sleep(nanoseconds: 5_000_000_000)
            return nil
        }
        let right = TestStream { _ in
            try await Task.sleep(nanoseconds: 5_000_000_000)
            return nil
        }
        let start = Date()
        do {
            try await Pump(configuration: PumpConfiguration(idleTimeout: 0.1)).run(left: left, right: right)
            XCTFail("Expected idle timeout")
        } catch {
            XCTAssertLessThan(Date().timeIntervalSince(start), 2)
            XCTAssertTrue(error is PumpError || error is CancellationError)
        }
        XCTAssertGreaterThanOrEqual(left.cancelCount, 1)
        XCTAssertGreaterThanOrEqual(right.cancelCount, 1)
    }
}
