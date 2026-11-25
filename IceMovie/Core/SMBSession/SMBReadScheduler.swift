import Foundation
import IceCore

/// 读取优先级。数值越小越先执行。
public enum SMBReadPriority: Int, Sendable, Comparable, CaseIterable {
    case playback = 0
    /// 字幕窗口读取：用户可见，必须排在播放预读之前，否则首屏字幕会被 24MB 预读拖住。
    case subtitle = 1
    /// 后台预读与目录/索引扫描：可让位于播放与字幕。
    case enumeration = 2
    case thumbnail = 3

    public static func < (lhs: SMBReadPriority, rhs: SMBReadPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var label: String {
        switch self {
        case .playback: "playback"
        case .subtitle: "subtitle"
        case .enumeration: "enumeration"
        case .thumbnail: "thumbnail"
        }
    }
}

public enum SMBReadError: LocalizedError, Sendable, Equatable {
    case timeout(TimeInterval)
    case disconnected
    case cancelled
    case underlying(String)

    public var errorDescription: String? {
        switch self {
        case .timeout(let seconds):
            "读取超时（\(String(format: "%.1f", seconds))s）"
        case .disconnected:
            "连接已断开，挂起的读取已终止"
        case .cancelled:
            "读取已取消"
        case .underlying(let detail):
            "读取失败：\(detail)"
        }
    }
}

/// 单线程读调度器：所有 SMB 读取经同一队列串行执行，按优先级出队。
///
/// 这样播放读取可以插到抽帧读取之前，同时避免同时向 libsmb2 句柄发起并发读取。
public final class SMBReadScheduler: @unchecked Sendable {
    private struct Job {
        let id: UInt64
        let owner: UUID?
        let priority: SMBReadPriority
        let enqueuedAt: Date
        let timeout: TimeInterval
        let operation: @Sendable () throws -> Data
        let continuation: CheckedContinuation<Data, Error>
    }

    private let condition = NSCondition()
    private var pending: [UInt64] = []
    private var jobs: [UInt64: Job] = [:]
    private var nextID: UInt64 = 0
    private var workerRunning = false
    private var runningID: UInt64?
    private var runningTimedOutID: UInt64?
    private var stopped = false
    private var limitBytesPerSecond = 0
    private let label: String

    public init(label: String = "smb-read") {
        self.label = label
    }

    deinit {
        shutdown()
    }

    public var pendingCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return pending.count
    }

    /// 仅用于带宽验收：限制调度器的总读取速率（字节/秒）。0 表示不限制。
    public func setLimit(bytesPerSecond: Int) {
        condition.lock()
        limitBytesPerSecond = max(0, bytesPerSecond)
        condition.unlock()
        Log.info(.smb, "读调度限速=\(max(0, bytesPerSecond) / 1024)KB/s")
    }

    /// 提交一次读取。排队任务超时立即返回；运行中的同步 SMB 操作会先标记超时，
    /// 等底层真正退出后再返回，保证旧操作退出前不会重开句柄或启动下一次读取。
    public func submit(
        owner: UUID? = nil,
        priority: SMBReadPriority,
        timeout: TimeInterval = 30,
        operation: @escaping @Sendable () throws -> Data
    ) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            condition.lock()
            guard !stopped else {
                condition.unlock()
                continuation.resume(throwing: SMBReadError.disconnected)
                return
            }

            nextID += 1
            let id = nextID
            jobs[id] = Job(
                id: id,
                owner: owner,
                priority: priority,
                enqueuedAt: Date(),
                timeout: timeout,
                operation: operation,
                continuation: continuation
            )
            pending.append(id)
            ensureWorkerLocked()
            condition.broadcast()
            condition.unlock()

            if timeout > 0 {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                    [weak self] in
                    self?.expire(id: id)
                }
            }
        }
    }

    /// 取消某个字节源的全部读取。调用方会立即收到取消错误；
    /// 若当前任务正在限速等待，worker 也会被唤醒并继续下一条请求。
    public func cancel(owner: UUID, error: SMBReadError = .cancelled) {
        condition.lock()
        let ids = jobs.compactMap { id, job in job.owner == owner ? id : nil }
        guard !ids.isEmpty else {
            condition.unlock()
            return
        }
        let cancelled = ids.compactMap { jobs.removeValue(forKey: $0) }
        let idSet = Set(ids)
        pending.removeAll { idSet.contains($0) }
        condition.broadcast()
        condition.unlock()

        for job in cancelled {
            job.continuation.resume(throwing: error)
        }
        Log.notice(.smb, "读调度取消 owner=\(owner.uuidString.prefix(8)) 数量=\(cancelled.count)")
    }

    /// 会话断开时调用：让所有排队与执行中的请求立即以断开错误结束。
    public func cancelAll(error: SMBReadError = .disconnected) {
        condition.lock()
        let all = jobs
        jobs.removeAll()
        pending.removeAll()
        condition.broadcast()
        condition.unlock()

        for job in all.values {
            job.continuation.resume(throwing: error)
        }
        if !all.isEmpty {
            Log.notice(.smb, "读调度终止挂起请求 数量=\(all.count) 原因=\(error.localizedDescription)")
        }
    }

    // MARK: - 内部

    private func ensureWorkerLocked() {
        guard !workerRunning, !stopped else { return }
        workerRunning = true
        let thread = Thread { [weak self] in
            self?.run()
        }
        thread.name = "com.wangzicheng.icemovie.\(label)"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    private func run() {
        while true {
            condition.lock()
            while pending.isEmpty && !stopped {
                condition.wait()
            }
            if stopped {
                condition.unlock()
                break
            }
            let id = pickNextLocked()
            guard let job = jobs[id] else {
                condition.unlock()
                continue
            }
            let limit = limitBytesPerSecond
            runningID = id
            condition.unlock()

            let startedAt = Date()
            var result: Result<Data, Error>
            do {
                result = .success(try job.operation())
            } catch {
                result = .failure(error)
            }

            condition.lock()
            let timedOut = runningTimedOutID == id
            runningID = nil
            runningTimedOutID = nil
            condition.unlock()

            // 带宽验收用：按单次读取大小折算应耗时间，超出部分补足。
            // 已超时的任务直接交付，不再增加无意义的限速等待。
            if !timedOut, limit > 0, case .success(let data) = result {
                let expected = Double(data.count) / Double(limit)
                let elapsed = Date().timeIntervalSince(startedAt)
                if expected > elapsed {
                    waitForRateLimit(id: id, duration: expected - elapsed)
                }
            }

            condition.lock()
            let shouldResume = jobs.removeValue(forKey: id) != nil
            condition.unlock()

            if shouldResume {
                if timedOut {
                    result = .failure(SMBReadError.timeout(job.timeout))
                }
                let waitMS = Int(startedAt.timeIntervalSince(job.enqueuedAt) * 1000)
                let runMS = Int(Date().timeIntervalSince(startedAt) * 1000)
                switch result {
                case .success(let data):
                    Log.debug(
                        .smb,
                        "读调度 \(job.priority.label) 等待=\(waitMS)ms 执行=\(runMS)ms 长度=\(data.count)B"
                    )
                case .failure(let error):
                    Log.debug(
                        .smb,
                        "读调度失败 \(job.priority.label) 等待=\(waitMS)ms 执行=\(runMS)ms \(error.localizedDescription)"
                    )
                }
                job.continuation.resume(with: result)
            }
        }

        condition.lock()
        workerRunning = false
        condition.unlock()
    }

    /// 取优先级最高、同优先级下最早入队的请求。
    private func pickNextLocked() -> UInt64 {
        var bestIndex = 0
        for index in pending.indices where index > 0 {
            guard let candidate = jobs[pending[index]],
                  let current = jobs[pending[bestIndex]] else { continue }
            if candidate.priority < current.priority {
                bestIndex = index
            }
        }
        return pending.remove(at: bestIndex)
    }

    private func expire(id: UInt64) {
        condition.lock()
        guard let job = jobs[id] else {
            condition.unlock()
            return
        }
        if runningID == id {
            // 同步 pread 不能被定时器安全中断。延迟到 operation 真正退出后再交付
            // timeout，避免调用方提前重开句柄，与仍持有 context 锁的旧读取重叠。
            runningTimedOutID = id
            condition.unlock()
            Log.notice(.smb, "运行中读取标记超时 \(job.priority.label)，等待底层退出")
            return
        }
        jobs.removeValue(forKey: id)
        pending.removeAll { $0 == id }
        condition.broadcast()
        condition.unlock()

        Log.notice(.smb, "读调度超时 \(job.priority.label) 等待=\(String(format: "%.1f", job.timeout))s")
        job.continuation.resume(throwing: SMBReadError.timeout(job.timeout))
    }

    private func shutdown() {
        condition.lock()
        stopped = true
        let all = jobs
        jobs.removeAll()
        pending.removeAll()
        condition.broadcast()
        condition.unlock()
        for job in all.values {
            job.continuation.resume(throwing: SMBReadError.cancelled)
        }
    }

    private func waitForRateLimit(id: UInt64, duration: TimeInterval) {
        let deadline = Date().addingTimeInterval(duration)
        condition.lock()
        while !stopped, jobs[id] != nil, Date() < deadline {
            condition.wait(until: min(deadline, Date().addingTimeInterval(0.1)))
        }
        condition.unlock()
    }
}
