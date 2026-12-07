import IceCore
import XCTest

/// 退后台收缩整条链路都靠这个广播；原因必须在 userInfo 里原样往返，
/// 否则播放引擎会把内存警告误当成退后台，把预算永久降级。
final class MemoryTrimTests: XCTestCase {

    func testReasonSurvivesNotificationRoundTrip() {
        for reason in [MemoryTrimReason.didEnterBackground, .memoryWarning] {
            let received = expectation(description: "收到 \(reason.rawValue)")
            var parsed: MemoryTrimReason?
            let token = NotificationCenter.default.addObserver(
                forName: .iceMemoryTrim,
                object: nil,
                queue: nil
            ) { notification in
                parsed = MemoryTrim.reason(from: notification)
                received.fulfill()
            }
            defer { NotificationCenter.default.removeObserver(token) }

            MemoryTrim.post(reason: reason)
            wait(for: [received], timeout: 1)
            XCTAssertEqual(parsed, reason)
        }
    }

    func testUnrelatedNotificationHasNoReason() {
        let notification = Notification(name: .iceMemoryTrim, object: nil, userInfo: nil)
        XCTAssertNil(MemoryTrim.reason(from: notification))

        let bogus = Notification(
            name: .iceMemoryTrim,
            object: nil,
            userInfo: [MemoryTrim.reasonKey: "not-a-reason"]
        )
        XCTAssertNil(MemoryTrim.reason(from: bogus))
    }

    /// 没有降级档的实现退化为「清空缓存」，且恢复预算时什么都不做。
    func testDefaultBudgetReductionOnlyTrimsWhenReducing() {
        final class Spy: MemoryPressureHandling, @unchecked Sendable {
            var pressureCount = 0
            func handleMemoryPressure() { pressureCount += 1 }
        }

        let spy = Spy()
        spy.setMemoryBudgetReduced(true)
        XCTAssertEqual(spy.pressureCount, 1)
        spy.setMemoryBudgetReduced(false)
        XCTAssertEqual(spy.pressureCount, 1, "恢复预算不应再清一次缓存")
    }
}
