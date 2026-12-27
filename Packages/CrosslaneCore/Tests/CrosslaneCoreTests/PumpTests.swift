import XCTest
@testable import CrosslaneCore

private enum PumpTestError: Error, Equatable {
    case readFailed
}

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
        } catch let error as PumpError {
            XCTAssertEqual(error, .idleTimeout)
            XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        } catch {
            XCTFail("Expected PumpError.idleTimeout, got \(error)")
        }
        XCTAssertGreaterThanOrEqual(left.cancelCount, 1)
        XCTAssertGreaterThanOrEqual(right.cancelCount, 1)
    }

    func testInvalidIdleTimeoutsAreRejected() async {
        for value in [0.0, -1.0, Double.infinity, Double.nan] {
            do {
                try await Pump(configuration: PumpConfiguration(idleTimeout: value)).run(
                    left: TestStream(),
                    right: TestStream()
                )
                XCTFail("Accepted invalid idle timeout \(value)")
            } catch let error as PumpError {
                XCTAssertEqual(error, .invalidIdleTimeout)
            } catch {
                XCTFail("Expected PumpError.invalidIdleTimeout, got \(error)")
            }
        }
    }

    func testReadFailureIsPreservedAndCancelsBothSides() async {
        let left = TestStream(readHandler: { _ in throw PumpTestError.readFailed })
        let right = TestStream(readHandler: { _ in
            try await Task.sleep(nanoseconds: 5_000_000_000)
            return nil
        })

        do {
            try await Pump(configuration: PumpConfiguration(idleTimeout: nil)).run(left: left, right: right)
            XCTFail("Expected the read failure")
        } catch let error as PumpTestError {
            XCTAssertEqual(error, .readFailed)
        } catch {
            XCTFail("Expected PumpTestError.readFailed, got \(error)")
        }
        XCTAssertEqual(left.cancelCount, 1)
        XCTAssertEqual(right.cancelCount, 1)
    }

    func testExternalCancellationStopsBothDirections() async {
        let readsStarted = LockedBox(0)
        let left = TestStream(readHandler: { _ in
            readsStarted.update { $0 += 1 }
            try await Task.sleep(nanoseconds: 5_000_000_000)
            return nil
        })
        let right = TestStream(readHandler: { _ in
            readsStarted.update { $0 += 1 }
            try await Task.sleep(nanoseconds: 5_000_000_000)
            return nil
        })
        let task = Task {
            try await Pump(configuration: PumpConfiguration(idleTimeout: nil)).run(left: left, right: right)
        }

        let deadline = Date().addingTimeInterval(1)
        while readsStarted.read() < 2 && Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(readsStarted.read(), 2)
        task.cancel()
        do {
            try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
        XCTAssertEqual(left.cancelCount, 1)
        XCTAssertEqual(right.cancelCount, 1)
    }
}
