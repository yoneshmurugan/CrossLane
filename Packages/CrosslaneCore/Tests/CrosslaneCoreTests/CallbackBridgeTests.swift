import XCTest
@testable import CrosslaneCore

private typealias IntCompletion = @Sendable (Result<Int, Error>) -> Void

private enum CallbackTestError: Error, Equatable {
    case registrationFailed
}

final class CallbackBridgeTests: XCTestCase {
    func testImmediateResultWinsAndDuplicateCallbackIsIgnored() async throws {
        let calls = LockedBox(0)
        let value: Int = try await withCallbackTimeout(seconds: 1) { completion in
            calls.update { $0 += 1 }
            completion(.success(7))
            completion(.success(8))
        }
        XCTAssertEqual(value, 7)
        XCTAssertEqual(calls.read(), 1)
    }

    func testSynchronousRegistrationErrorIsPreserved() async {
        do {
            let _: Int = try await withCallbackTimeout(seconds: 1) { _ in
                throw CallbackTestError.registrationFailed
            }
            XCTFail("Expected the registration error")
        } catch let error as CallbackTestError {
            XCTAssertEqual(error, .registrationFailed)
        } catch {
            XCTFail("Expected CallbackTestError, got \(error)")
        }
    }

    func testTimeoutReleasesWaiterAndLateCallbacksAreIgnored() async {
        let saved = LockedBox<IntCompletion?>(nil)
        do {
            let _: Int = try await withCallbackTimeout(seconds: 0.05) { completion in
                saved.update { $0 = completion }
            }
            XCTFail("Expected a timeout")
        } catch let error as ConnectorError {
            XCTAssertEqual(error, .timeout)
        } catch {
            XCTFail("Expected ConnectorError.timeout, got \(error)")
        }

        let completion = saved.read()
        XCTAssertNotNil(completion)
        completion?(.success(1))
        completion?(.failure(CallbackTestError.registrationFailed))
    }

    func testInvalidTimeoutsAreRejectedBeforeConversion() async {
        for value in [0.0, -1.0, Double.infinity, Double.nan, 3_601.0] {
            do {
                let _: Int = try await withCallbackTimeout(seconds: value) { completion in
                    completion(.success(1))
                }
                XCTFail("Accepted invalid callback timeout \(value)")
            } catch {}
        }
    }

    func testCancellationReleasesWaiterAndLateCallbackIsIgnored() async {
        let started = LockedBox(false)
        let saved = LockedBox<IntCompletion?>(nil)
        let task = Task { () -> Int in
            let value: Int = try await withCallbackTimeout(seconds: 60) { completion in
                saved.update { $0 = completion }
                started.update { $0 = true }
            }
            return value
        }
        let deadline = Date().addingTimeInterval(1)
        while !started.read() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertTrue(started.read())
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
        saved.read()?(.success(9))
    }
}
