import Foundation
import SMBSession
import XCTest

final class SMBReadSchedulerTests: XCTestCase {
    func testPriorityOrderPlaybackBeforeEnumerationBeforeThumbnail() async {
        let scheduler = SMBReadScheduler(label: "test-priority")
        let order = OrderBox()
        let gate = DispatchSemaphore(value: 0)
        let started = expectation(description: "worker started")

        let blocker = Task {
            _ = try? await scheduler.submit(priority: .thumbnail) {
                started.fulfill()
                gate.wait()
                return Data([0])
            }
        }
        await fulfillment(of: [started], timeout: 1)

        let thumbnail = Task {
            _ = try? await scheduler.submit(priority: .thumbnail) {
                order.append("thumbnail")
                return Data()
            }
        }
        let enumeration = Task {
            _ = try? await scheduler.submit(priority: .enumeration) {
                order.append("enumeration")
                return Data()
            }
        }
        let playback = Task {
            _ = try? await scheduler.submit(priority: .playback) {
                order.append("playback")
                return Data()
            }
        }

        while scheduler.pendingCount < 3 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        gate.signal()

        _ = await (blocker.value, thumbnail.value, enumeration.value, playback.value)
        XCTAssertEqual(order.values, ["playback", "enumeration", "thumbnail"])
    }

    func testRunningTimeoutWaitsForOperationBeforeStartingNextRead() async {
        let scheduler = SMBReadScheduler(label: "test-running-timeout")
        let gate = DispatchSemaphore(value: 0)
        let started = expectation(description: "第一个读取已开始")
        let order = OrderBox()

        let first = Task {
            try await scheduler.submit(priority: .playback, timeout: 0.05) {
                order.append("first-start")
                started.fulfill()
                gate.wait()
                order.append("first-end")
                return Data([1])
            }
        }
        await fulfillment(of: [started], timeout: 1)
        try? await Task.sleep(for: .milliseconds(120))

        let second = Task {
            try await scheduler.submit(priority: .playback) {
                order.append("second")
                return Data([2])
            }
        }
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(order.values, ["first-start"], "旧 pread 未退出前不能启动下一次读取")

        gate.signal()
        do {
            _ = try await first.value
            XCTFail("运行中的读取结束后应交付超时")
        } catch let error as SMBReadError {
            XCTAssertEqual(error, .timeout(0.05))
        } catch {
            XCTFail("错误类型不对：\(error)")
        }
        _ = try? await second.value
        XCTAssertEqual(order.values, ["first-start", "first-end", "second"])
    }

    func testPendingTimeoutStillReturnsWithoutReleasingWorker() async {
        let scheduler = SMBReadScheduler(label: "test-pending-timeout")
        let gate = DispatchSemaphore(value: 0)
        let started = expectation(description: "阻塞读取已开始")
        let blocker = Task {
            _ = try? await scheduler.submit(priority: .playback) {
                started.fulfill()
                gate.wait()
                return Data()
            }
        }
        await fulfillment(of: [started], timeout: 1)

        let began = Date()
        do {
            _ = try await scheduler.submit(priority: .playback, timeout: 0.05) { Data([2]) }
            XCTFail("排队读取应超时")
        } catch let error as SMBReadError {
            XCTAssertEqual(error, .timeout(0.05))
        } catch {
            XCTFail("错误类型不对：\(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.5)

        gate.signal()
        _ = await blocker.value
    }

    func testCancelAllTerminatesPendingRequests() async {
        let scheduler = SMBReadScheduler(label: "test-cancel")
        let gate = DispatchSemaphore(value: 0)
        let started = expectation(description: "worker started")

        let blocker = Task {
            _ = try? await scheduler.submit(priority: .playback) {
                started.fulfill()
                gate.wait()
                return Data()
            }
        }
        await fulfillment(of: [started], timeout: 1)

        let pending = Task {
            try await scheduler.submit(priority: .thumbnail) {
                Data()
            }
        }
        while scheduler.pendingCount < 1 {
            try? await Task.sleep(for: .milliseconds(5))
        }

        scheduler.cancelAll(error: .disconnected)

        do {
            _ = try await pending.value
            XCTFail("挂起请求应被终结")
        } catch let error as SMBReadError {
            XCTAssertEqual(error, .disconnected)
        } catch {
            XCTFail("错误类型不对：\(error)")
        }

        gate.signal()
        _ = await blocker.value
    }

    func testCancelOwnerInterruptsRateLimitWaitAndUnblocksCaller() async {
        let scheduler = SMBReadScheduler(label: "test-owner-cancel")
        let owner = UUID()
        let started = expectation(description: "read started")
        scheduler.setLimit(bytesPerSecond: 100)

        let first = Task {
            try await scheduler.submit(owner: owner, priority: .playback) {
                started.fulfill()
                return Data(repeating: 1, count: 100)
            }
        }
        await fulfillment(of: [started], timeout: 1)
        // worker 已拿到结果，正在按 100B/s 做 1 秒限速等待。
        try? await Task.sleep(for: .milliseconds(80))

        let began = Date()
        scheduler.cancel(owner: owner)
        do {
            _ = try await first.value
            XCTFail("应按 owner 取消")
        } catch let error as SMBReadError {
            XCTAssertEqual(error, .cancelled)
        } catch {
            XCTFail("错误类型不对：\(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.5)

        scheduler.setLimit(bytesPerSecond: 0)
        let next = try? await scheduler.submit(priority: .playback) {
            Data([2])
        }
        XCTAssertEqual(next, Data([2]), "取消旧 owner 后队列应立即继续")
    }

    func testShutdownCancelsPendingAndRejectsLateSubmit() async {
        let scheduler = SMBReadScheduler(label: "test-shutdown")
        let gate = DispatchSemaphore(value: 0)
        let started = expectation(description: "worker started")
        let blocker = Task {
            _ = try? await scheduler.submit(priority: .playback) {
                started.fulfill()
                gate.wait()
                return Data([1])
            }
        }
        await fulfillment(of: [started], timeout: 1)
        let pending = Task {
            try await scheduler.submit(priority: .thumbnail) { Data([2]) }
        }
        while scheduler.pendingCount < 1 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        scheduler.shutdown()
        do {
            _ = try await pending.value
            XCTFail("关闭后排队请求应被取消")
        } catch let error as SMBReadError {
            XCTAssertEqual(error, .cancelled)
        } catch {
            XCTFail("错误类型不对：\(error)")
        }
        do {
            _ = try await scheduler.submit(priority: .playback) { Data([3]) }
            XCTFail("关闭后不得再接受新提交")
        } catch let error as SMBReadError {
            XCTAssertEqual(error, .disconnected)
        } catch {
            XCTFail("错误类型不对：\(error)")
        }
        gate.signal()
        _ = await blocker.value
        // 可重复关闭，不崩溃也不重复 resume。
        scheduler.shutdown()
    }


}

private final class OrderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func append(_ value: String) {
        lock.lock()
        storage.append(value)
        lock.unlock()
    }
}
