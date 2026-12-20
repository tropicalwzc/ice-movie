import IceCore
@testable import IceMovie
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
final class LifecycleHeartbeatTests: XCTestCase {
    func testLaunchGapUsesRealElapsedTime() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let previous = now.addingTimeInterval(-7_200)
        let gap = LifecycleHeartbeat.launchGap(previous: previous, now: now)
        XCTAssertEqual(gap ?? 0, 7_200, accuracy: 0.01)
        XCTAssertNil(LifecycleHeartbeat.launchGap(previous: nil, now: now))
    }

    func testColdStartSnapshotPreservesPreviousAliveAndGapBeforeReset() throws {
        LifecycleHeartbeat.resetStateForTesting(clearStorage: true)
        defer { LifecycleHeartbeat.resetStateForTesting(clearStorage: true) }
        let now = Date()
        let previous = now.addingTimeInterval(-7_200)
        UserDefaults.standard.set(previous, forKey: "lifecycle.lastAliveAt")

        LifecycleHeartbeat.noteLaunchAndLog()
        let summary = LifecycleHeartbeat.lastAliveSummary()
        let gapString = try XCTUnwrap(summary["lastAliveGapSeconds"])
        let gap = try XCTUnwrap(Double(gapString))
        XCTAssertEqual(gap, 7_200, accuracy: 5)
        XCTAssertNotNil(summary["lastAliveAt"])
        XCTAssertNotNil(summary["sessionID"])
        XCTAssertNotNil(summary["bootTime"])
        XCTAssertNotNil(summary["bootUptimeSeconds"])

        let recordURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ice-heartbeat-launch.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: recordURL.path))
        let record = try JSONSerialization.jsonObject(with: Data(contentsOf: recordURL)) as? [String: String]
        XCTAssertNotNil(record?["lastAliveAt"])
        XCTAssertNotNil(record?["sessionID"])
        XCTAssertEqual(Double(record?["lastAliveGapSeconds"] ?? "") ?? 0, 7_200, accuracy: 5)
    }

    func testSceneTransitionsPersistAndDoNotChangeLaunchSnapshot() throws {
        LifecycleHeartbeat.resetStateForTesting(clearStorage: true)
        defer { LifecycleHeartbeat.resetStateForTesting(clearStorage: true) }
        UserDefaults.standard.set(Date().addingTimeInterval(-120), forKey: "lifecycle.lastAliveAt")
        LifecycleHeartbeat.noteLaunchAndLog()
        let before = LifecycleHeartbeat.lastAliveSummary()
        LifecycleHeartbeat.recordSceneTransition(background: true, label: "background")
        LifecycleHeartbeat.recordSceneTransition(background: false, label: "active")
        LifecycleHeartbeat.markAliveNow()
        let after = LifecycleHeartbeat.lastAliveSummary()
        XCTAssertEqual(before["lastAliveGapSeconds"], after["lastAliveGapSeconds"])
        XCTAssertEqual(before["lastAliveAt"], after["lastAliveAt"])
        XCTAssertTrue(after["lastSceneEvent"]?.contains("active") == true)
    }
}
