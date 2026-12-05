import XCTest
@testable import Paranoid

/// Node calls that wait (for example behind a long chain check) must not take Swift's cooperative threads,
/// or every other async task in the app stalls until it is restarted.
final class NodeWorkTests: XCTestCase {
    func testWaitingNodeCallsDoNotStallOtherWork() async {
        let gate = DispatchSemaphore(value: 0)
        let waiting = (0..<24).map { _ in Task { await NodeWork.detached { gate.wait(); return 1 }.value } }
        let started = Date()
        let answer = await Task.detached { 42 }.value
        XCTAssertEqual(answer, 42)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "other async work still runs while node calls wait")
        for _ in waiting { gate.signal() }
        var total = 0
        for task in waiting { total += await task.value }
        XCTAssertEqual(total, 24)
    }

    func testThrowingNodeWorkPassesErrorsThrough() async {
        do {
            _ = try await NodeWork.detached { () throws -> Int in throw AppFailure("node said no") }.value
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "node said no")
        }
    }
}
