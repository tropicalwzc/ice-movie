import Foundation
import IceCore

/// 跨 actor 传递 `SMB2FileHandle` 的盒子。句柄本身由 SMBClient 串行创建，这里只做所有权转移。
struct SMBHandleBox: @unchecked Sendable {
    let handle: SMB2FileHandle
}

/// 重开文件句柄的闭包。会话重连后用它恢复读取。
struct SMBHandleProvider: @unchecked Sendable {
    let open: () async throws -> SMBHandleBox

    init(open: @escaping () async throws -> SMBHandleBox) {
        self.open = open
    }
}

/// SMB 文件的字节源。
///
/// - 所有读取经 `SMBReadScheduler` 串行排队，按优先级出队（播放 > 枚举 > 抽帧）；
/// - 1 MB 分块，默认约 512 块预读环；播放源按顺序读时在后台预读；
/// - 显式区分播放头、解封装读头和预读最远点，seek 优先复用连续缓存；
/// - 句柄失效时重开一次并重试同一偏移。
final class SMBFileByteSource: ByteSource, BufferMetricsProviding, NetworkSpeedProviding,
    BufferRetentionProviding, SeekAwareByteSource, SeekCacheProviding, BufferSupplyProviding,
    PrefetchCancelling, PrefetchControlling, ReadCancelling, ReadStatsProviding, MemoryPressureHandling,
    @unchecked Sendable {
    private let scheduler: SMBReadScheduler
    private let priority: SMBReadPriority
    private let readOwnerID = UUID()
    private let reopen: SMBHandleProvider?
    private let lengthValue: Int64?
    private let chunkSize: Int
    private let ring: SMBChunkRing

    private var handle: SMB2FileHandle
    private let lock = NSLock()
    private var closed = false
    private var prefetchTask: Task<Void, Never>?
    private var prefetchActive = false
    private var prefetchGeneration = 0

    /// 播放头：当前播放位置对应的估算字节偏移，由播放引擎定期写入。
    private var playhead: Int64 = 0
    /// 解封装读头：解封装器已经消费到的字节偏移。
    private var readHead: Int64 = -1
    /// 预读最远点：从读头起连续预读到达的末尾。
    private var prefetchHead: Int64 = 0
    /// 回看窗口起点。
    private var windowStart: Int64 = 0
    private var ringResetTotal = 0
    private var seekHitTotal = 0
    private var seekMissTotal = 0
    private var lastSeekHit = false
    private let seekCacheEnabled: Bool

    private var reachedEOF = false
    /// 起播前关闭后台预读，避免容器探测/首帧阶段先填 512MB。
    private var prefetchEnabled = false
    /// 收到内存警告后，本会话改用 64MB 前向窗口，避免压力解除前再次填满大环。
    private var memoryPressureLimited = false
    /// 退后台期间临时降级；回到前台时用 `setMemoryBudgetReduced(false)` 恢复。
    private var budgetReduced = false
    /// 音频/视频供给低于安全水位时暂停预读，避免预读和播放读抢 SMB 带宽。
    private var supplyLow = false
    private var speedSamples: [(time: Double, bytes: Int)] = []
    private var retainBackBytes: Int64 = 0
    private var readCountValue = 0
    private var bytesReadValue: Int64 = 0
    private var smallReadCountValue = 0
    /// 元数据小读的独立缓存：避免为 64KB 请求拉 1MB 块，也避免相邻小读重复走网络。
    private struct SmallRange {
        let offset: Int64
        let data: Data
    }
    private var smallRanges: [SmallRange] = []
    /// 容器头固定保留 16MB：MP4 moov 在尾部时，回到头部不重新走网络。
    private let headerPinBytes: Int64 = 16 << 20
    private var pinnedHeaderRanges: [SmallRange] = []

    var length: Int64? { lengthValue }

    var readStats: ByteSourceReadStats {
        lock.withLock {
            ByteSourceReadStats(
                readCount: readCountValue,
                bytesRead: bytesReadValue,
                smallReadCount: smallReadCountValue
            )
        }
    }

    /// 最近约 2 秒的实际网络下载速度（含预读）。
    var downloadBytesPerSecond: Double {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        speedSamples.removeAll { now - $0.time > 2.5 }
        let samples = speedSamples
        lock.unlock()
        guard let first = samples.first else { return 0 }
        let bytes = samples.reduce(0) { $0 + $1.bytes }
        let span = max(0.5, min(2.5, now - first.time))
        return Double(bytes) / span
    }

    var ringResetCount: Int { lock.withLock { ringResetTotal } }
    var seekCacheHits: Int { lock.withLock { seekHitTotal } }
    var seekCacheMisses: Int { lock.withLock { seekMissTotal } }
    var lastSeekCacheHit: Bool { lock.withLock { lastSeekHit } }
    var playheadByteOffset: Int64 { lock.withLock { playhead } }
    var readHeadByteOffset: Int64 { lock.withLock { readHead } }
    var prefetchHeadByteOffset: Int64 { lock.withLock { prefetchHead } }

    func setPrefetchEnabled(_ enabled: Bool) {
        lock.withLock { prefetchEnabled = enabled }
        guard enabled else { return }
        let end = lock.withLock { readHead >= 0 ? max(readHead, playhead) : -1 }
        guard end >= 0 else { return }
        schedulePrefetch(after: end)
        diag("prefetch enabled from=\(end)")
    }

    /// 停止播放/切换文件时立即让旧预读退出；最多再完成一个在途 1MB 读。
    func cancelPrefetch() {
        let task = lock.withLock { () -> Task<Void, Never>? in
            prefetchGeneration += 1
            let task = prefetchTask
            prefetchTask = nil
            prefetchActive = false
            return task
        }
        task?.cancel()
        diag("prefetch cancel")
    }

    /// 内存警告时立即释放大环和辅助小读缓存，并把后续窗口降到 64MB。
    /// 保留预读开关，下一块播放数据到达后按降级预算恢复供给。
    func handleMemoryPressure() {
        let state = lock.withLock { () -> (task: Task<Void, Never>?, enabled: Bool, end: Int64) in
            memoryPressureLimited = true
            return trimCachesLocked()
        }
        resumePrefetch(state)
        diag("memory pressure cache reset")
    }

    /// 退后台时立即释放大环和辅助小读缓存，并把后续窗口临时降到 64MB；
    /// 回到前台调用 `setMemoryBudgetReduced(false)` 恢复原预算。
    func setMemoryBudgetReduced(_ reduced: Bool) {
        let state = lock.withLock { () -> (task: Task<Void, Never>?, enabled: Bool, end: Int64) in
            let changed = budgetReduced != reduced
            budgetReduced = reduced
            guard changed else { return (nil, false, -1) }
            return reduced ? trimCachesLocked() : restoreBudgetLocked()
        }
        resumePrefetch(state)
        diag("memory budget reduced=\(reduced)")
    }

    /// 清空大环与辅助小读缓存；调用方必须持有 `lock`。
    private func trimCachesLocked() -> (task: Task<Void, Never>?, enabled: Bool, end: Int64) {
        prefetchGeneration += 1
        let task = prefetchTask
        prefetchTask = nil
        prefetchActive = false
        smallRanges.removeAll()
        pinnedHeaderRanges.removeAll()
        ring.reset()
        updateRetentionLocked()
        return (task, prefetchEnabled, max(readHead, playhead))
    }

    /// 恢复原预算；调用方必须持有 `lock`。
    private func restoreBudgetLocked() -> (task: Task<Void, Never>?, enabled: Bool, end: Int64) {
        updateRetentionLocked()
        return (nil, prefetchEnabled, max(readHead, playhead))
    }

    private func resumePrefetch(_ state: (task: Task<Void, Never>?, enabled: Bool, end: Int64)) {
        state.task?.cancel()
        if state.enabled, state.end >= 0 {
            schedulePrefetch(after: state.end)
        }
    }

    /// 取消准备中的容器读取。关闭句柄会让在途 pread 与排队读取尽快失败，
    /// 同时阻止失败重试重新打开文件。
    func cancelReads() {
        let state = lock.withLock { () -> (task: Task<Void, Never>?, handle: SMB2FileHandle?) in
            guard !closed else { return (nil, nil) }
            closed = true
            prefetchGeneration += 1
            let task = prefetchTask
            prefetchTask = nil
            prefetchActive = false
            // 显式关闭播放/取消读取时立即释放小读与容器头缓存，不等对象释放。
            smallRanges.removeAll()
            pinnedHeaderRanges.removeAll()
            return (task, handle)
        }
        // 先让 AVIO 等待的 continuation 立即返回；句柄关闭可能受 libsmb2
        // 上下文锁影响，放到独立任务里完成，不能阻塞 UI 取消动作。
        scheduler.cancel(owner: readOwnerID)
        state.task?.cancel()
        ring.reset()
        if let handle = state.handle {
            // 取消只提前 resume 调用方；后台等 worker 退出后再 close。
            scheduleHandleClose(handle)
        }
        diag("reads cancel")
    }

    /// 重连后旧客户端上下文里的句柄已随旧上下文释放；正常路径只做本地
    /// client/代次校验，不每块读回问 actor；发现失效才请求重开并把新句柄
    /// 与取消事务原子提交。
    private func refreshedBox(_ box: SMBHandleBox) async throws -> SMBHandleBox {
        if box.handle.isLocallyUsable { return box }
        guard let reopen else { return box }
        try throwIfClosed()
        let newBox = try await reopen.open()
        try adopt(newBox)
        return newBox
    }

    /// 将重开得到的新句柄纳入源状态。取消/关闭期间才拿到的新句柄必须立即
    /// 关闭并报错，避免并发重开泄漏句柄。关闭旧句柄不能占用 Swift 并发线程：
    /// 同源预读可能仍在同一句柄上执行同步 pread（等待 SMB 回包最长 30s），
    /// 因此和 cancelReads 一样交给后台任务等待调度器空闲后再 close。
    private func adopt(_ newBox: SMBHandleBox) throws {
        let outcome = lock.withLock { () -> (wasClosed: Bool, old: SMB2FileHandle?) in
            if closed { return (true, nil) }
            let old = handle
            handle = newBox.handle
            return (false, old)
        }
        if outcome.wasClosed {
            scheduleHandleClose(newBox.handle)
            throw ByteSourceError.closed
        }
        if let old = outcome.old, old !== newBox.handle {
            scheduleHandleClose(old)
        }
    }

    /// 等待调度器上该源的同步 pread 退出后在后台关闭句柄；不在并发线程上
    /// 持上下文锁等待 SMB 回包。
    ///
    /// 注意残余窗口：`waitUntilIdle(owner:)` 只等待调度器当前正在运行的该 owner
    /// job；若某次读取已通过 `currentHandleBox()` 捕获旧句柄、但尚未 submit，
    /// 它可能在 close 之后才进入调度器。该窗口是安全的（不构成 UAF），因为
    /// `SMB2FileHandle.close()` 会取上下文锁并清空内部 handle，迟到 pread 在
    /// `withValidHandle` 中看到 nil 后直接返回 EBADF，不会再触碰旧 smb2fh。
    private func scheduleHandleClose(_ handle: SMB2FileHandle) {
        let scheduler = self.scheduler
        let owner = readOwnerID
        Task.detached(priority: .utility) {
            await scheduler.waitUntilIdle(owner: owner)
            handle.close()
        }
    }

    private func throwIfClosed() throws {
        if lock.withLock({ closed }) { throw ByteSourceError.closed }
    }

    private func normalizedReadError(_ error: any Error) -> any Error {
        if error is CancellationError { return error }
        if let readError = error as? SMBReadError, readError == .cancelled {
            return ByteSourceError.closed
        }
        return error
    }

    private func isTerminalReadError(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        if error is ByteSourceError { return true }
        if let readError = error as? SMBReadError, readError == .cancelled { return true }
        return lock.withLock { closed }
    }

    func setSupply(audioAhead: Double, videoAhead: Double) {
        lock.withLock {
            // 只在音频接近断流时暂停预读；视频领先低不代表音频危险。
            // 纯视频没有音频时 audioAhead 传 15，不会误暂停。
            supplyLow = audioAhead < 1.0
        }
    }

    func setRetainBackBytes(_ bytes: Int64) {
        lock.withLock {
            retainBackBytes = max(0, bytes)
            updateRetentionLocked()
        }
    }

    /// 播放引擎定期写入播放头；回看窗口与淘汰顺序都依赖这个位置。
    func setPlayhead(byteOffset: Int64) {
        let target = max(0, min(byteOffset, lengthValue ?? byteOffset))
        lock.lock()
        playhead = target
        updateRetentionLocked()
        let keepTo = target + forwardBudgetLocked()
        ring.trim(keepFrom: windowStart, keepTo: keepTo, pinHeaderBytes: headerPinBytes)
        lock.unlock()
    }

    /// 从指定偏移起连续可用的字节数；包含解封装已读和预读环两部分。
    func bufferedBytes(from offset: Int64) -> Int64 {
        let target = max(0, offset)
        if let lengthValue, target >= lengthValue { return 0 }
        return max(0, ring.contiguousEnd(from: target) - target)
    }

    /// 兼容旧接口：从当前播放头起算。
    var bufferedAheadBytes: Int64 {
        let head = lock.withLock { playhead }
        return bufferedBytes(from: head)
    }

    init(
        handle: SMB2FileHandle,
        length: Int64?,
        reopen: SMBHandleProvider?,
        scheduler: SMBReadScheduler,
        priority: SMBReadPriority,
        chunkSize: Int = 1 << 20,
        ringCapacity: Int = 24
    ) {
        self.handle = handle
        self.lengthValue = length
        self.reopen = reopen
        self.scheduler = scheduler
        self.priority = priority
        self.chunkSize = max(1, chunkSize)
        self.ring = SMBChunkRing(chunkSize: chunkSize, capacity: ringCapacity)

        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "-smbSeekCache"),
           arguments.indices.contains(index + 1),
           let value = Int(arguments[index + 1]) {
            self.seekCacheEnabled = value != 0
        } else {
            self.seekCacheEnabled = true
        }
        let capacityBytes = Int64(self.ring.capacity) * Int64(self.chunkSize)
        self.ring.setRetentionWindow(start: 0, focus: 0, end: capacityBytes)
        self.ring.setHeaderPinBytes(self.headerPinBytes)
    }

    func read(at offset: Int64, count: Int) async throws -> Data {
        guard count > 0 else { return Data() }
        if Task.isCancelled { throw CancellationError() }
        let closedNow = lock.withLock { closed }
        guard !closedNow else { throw ByteSourceError.closed }
        if let length, offset >= length { return Data() }
        if count < chunkSize {
            lock.withLock { smallReadCountValue += 1 }
        }

        // 容器头区间优先命中固定缓存，任何大小的读都可以复用。
        if let cached = pinnedHeaderRead(at: offset, count: count) {
            Log.debug(.smb, "容器头命中 偏移=\(offset) 长度=\(cached.count)")
            if priority == .playback, !cached.isEmpty {
                schedulePrefetch(after: offset + Int64(cached.count))
            }
            return cached
        }

        if priority == .playback, !lock.withLock({ reachedEOF }) {
            if let cached = ring.readAvailable(at: offset, count: count) {
                Log.debug(.smb, "预读命中 偏移=\(offset) 长度=\(cached.count) 优先级=\(priority.label)")
                schedulePrefetch(after: offset + Int64(cached.count))
                return cached
            }
        } else if let cached = ring.readAvailable(at: offset, count: count) {
            return cached
        }

        // 打开阶段的元数据读通常只有几十 KB：按请求区间精确读，不放大成 1MB 块。
        if count < chunkSize {
            if let cached = smallRangeRead(at: offset, count: count) {
                Log.debug(.smb, "小读命中 偏移=\(offset) 长度=\(cached.count)")
                if priority == .playback, !cached.isEmpty {
                    schedulePrefetch(after: offset + Int64(cached.count))
                }
                return cached
            }
            let data = try await fetchExact(at: offset, count: count)
            try throwIfClosed()
            storeSmallRange(data, at: offset)
            if priority == .playback, !data.isEmpty {
                // seek 后的 AVIO 窗口从 64KB 增长，第一块小读就要恢复预读，
                // 不能等窗口扩到 1MB 才开始补前向数据。
                schedulePrefetch(after: offset + Int64(data.count))
            }
            return data
        }

        let requestEnd = offset + Int64(count)
        var chunkStart = aligned(offset)
        var result = Data()

        while chunkStart < requestEnd {
            if let length, chunkStart >= length { break }

            let chunk: Data
            if let cached = ring.chunk(at: chunkStart) {
                chunk = cached
            } else {
                chunk = try await fetchChunk(at: chunkStart)
                try throwIfClosed()
                ring.store(chunk, at: chunkStart)
            }

            let inside = Int(max(0, offset - chunkStart))
            if inside < chunk.count {
                let take = min(count - result.count, chunk.count - inside)
                result.append(chunk.subdata(in: inside..<(inside + take)))
            }
            if chunk.count < chunkSize {
                lock.withLock { reachedEOF = true }
                break
            }
            chunkStart += Int64(chunkSize)
        }

        if result.count < count {
            if let length, offset + Int64(result.count) < length, !lock.withLock({ reachedEOF }) {
                // 中间缺块等异常情况，不把短读伪装成 EOF。
                Log.notice(.smb, "读取未满足 偏移=\(offset) 请求=\(count) 实际=\(result.count)")
            }
        }
        if priority == .playback, !result.isEmpty {
            schedulePrefetch(after: offset + Int64(result.count))
        }
        return result
    }

    func close() async {
        cancelReads()
    }

    // MARK: - 内部

    private func aligned(_ offset: Int64) -> Int64 {
        (offset / Int64(chunkSize)) * Int64(chunkSize)
    }

    private func currentHandleBox() -> SMBHandleBox {
        lock.withLock { SMBHandleBox(handle: handle) }
    }

    private func fetchChunk(
        at start: Int64,
        priority: SMBReadPriority? = nil
    ) async throws -> Data {
        let effectivePriority = priority ?? self.priority
        var box = currentHandleBox()
        var data = Data()
        var offset = start
        var remaining = chunkSize
        var retried = false

        while remaining > 0 {
            if Task.isCancelled { throw CancellationError() }
            if let length = lengthValue, offset >= length { break }
            let want: Int
            if let length = lengthValue {
                want = min(remaining, Int(max(0, length - offset)))
            } else {
                want = remaining
            }
            guard want > 0 else { break }

            do {
                box = try await refreshedBox(box)
                let part = try await submitRead(
                    box: box,
                    start: offset,
                    length: want,
                    priority: effectivePriority
                )
                if part.isEmpty { break }
                data.append(part)
                offset += Int64(part.count)
                remaining -= part.count
            } catch {
                let normalized = normalizedReadError(error)
                if isTerminalReadError(normalized) { throw normalized }
                guard !retried, let reopen else { throw normalized }
                retried = true
                Log.notice(
                    .smb,
                    "读取失败，重开句柄 偏移=\(offset) 优先级=\(effectivePriority.label) "
                        + normalized.localizedDescription
                )
                try throwIfClosed()
                let newBox = try await reopen.open()
                try adopt(newBox)
                box = newBox
            }
        }

        recordDownload(data.count)
        if !data.isEmpty {
            lock.withLock {
                readCountValue += 1
                bytesReadValue += Int64(data.count)
            }
        }
        return data
    }

    /// 精确读：按请求区间发起 pread，不再按 1MB 对齐整取。
    private func fetchExact(at offset: Int64, count: Int) async throws -> Data {
        var box = currentHandleBox()
        var cursor = offset
        var remaining = count
        var result = Data()
        var reopenAttempts = 0

        while remaining > 0 {
            if Task.isCancelled { throw CancellationError() }
            if let lengthValue, cursor >= lengthValue { break }
            let want: Int
            if let lengthValue {
                want = min(remaining, Int(max(0, lengthValue - cursor)))
            } else {
                want = remaining
            }
            guard want > 0 else { break }
            do {
                box = try await refreshedBox(box)
                let part = try await submitRead(
                    box: box,
                    start: cursor,
                    length: want,
                    priority: priority
                )
                if part.isEmpty { break }
                result.append(part)
                cursor += Int64(part.count)
                remaining -= part.count
            } catch {
                let normalized = normalizedReadError(error)
                if isTerminalReadError(normalized) { throw normalized }
                guard reopenAttempts < 3, let reopen else { throw normalized }
                Log.notice(
                    .smb,
                    "精确读失败，重开句柄 偏移=\(cursor) 优先级=\(priority.label) "
                        + normalized.localizedDescription
                )

                // 会话重连期间，另一路连接可能仍处于“正在连接”窗口。短暂退避后
                // 再重开，避免把可恢复的 SMB 瞬时断连升级为 FFmpeg 永久 -5。
                var reopenError: any Error = normalized
                var reopened = false
                while reopenAttempts < 3 {
                    reopenAttempts += 1
                    if reopenAttempts > 1 {
                        let delay = reopenAttempts == 2 ? 150 : 450
                        try? await Task.sleep(for: .milliseconds(delay))
                    }
                    if Task.isCancelled { throw CancellationError() }
                    try throwIfClosed()
                    do {
                        let newBox = try await reopen.open()
                        try adopt(newBox)
                        box = newBox
                        reopened = true
                        break
                    } catch {
                        let mapped = normalizedReadError(error)
                        if isTerminalReadError(mapped) { throw mapped }
                        reopenError = mapped
                    }
                }
                if !reopened { throw reopenError }
            }
        }

        if !result.isEmpty {
            lock.withLock {
                readCountValue += 1
                bytesReadValue += Int64(result.count)
            }
            recordDownload(result.count)
        }
        return result
    }

    private func smallRangeRead(at offset: Int64, count: Int) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard let index = smallRanges.firstIndex(where: {
            offset >= $0.offset && offset + Int64(count) <= $0.offset + Int64($0.data.count)
        }) else { return nil }
        let entry = smallRanges.remove(at: index)
        smallRanges.append(entry)
        let start = Int(offset - entry.offset)
        return entry.data.subdata(in: start..<(start + count))
    }

    private func pinnedHeaderRead(at offset: Int64, count: Int) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        let end = offset + Int64(count)
        guard let index = pinnedHeaderRanges.firstIndex(where: {
            offset >= $0.offset && end <= $0.offset + Int64($0.data.count)
        }) else { return nil }
        let entry = pinnedHeaderRanges.remove(at: index)
        pinnedHeaderRanges.append(entry)
        let start = Int(offset - entry.offset)
        return entry.data.subdata(in: start..<(start + count))
    }

    private func storeSmallRange(_ data: Data, at offset: Int64) {
        guard !data.isEmpty, data.count <= 256 * 1024 else { return }
        lock.lock()
        defer { lock.unlock() }
        if offset < headerPinBytes {
            pinnedHeaderRanges.removeAll { $0.offset == offset }
            pinnedHeaderRanges.append(SmallRange(offset: offset, data: data))
            var total = pinnedHeaderRanges.reduce(0) { $0 + $1.data.count }
            while total > Int(headerPinBytes), pinnedHeaderRanges.count > 1 {
                total -= pinnedHeaderRanges.removeFirst().data.count
            }
            return
        }
        smallRanges.removeAll { $0.offset == offset }
        smallRanges.append(SmallRange(offset: offset, data: data))
        while smallRanges.count > 4 {
            smallRanges.removeFirst()
        }
    }

    private func recordDownload(_ bytes: Int) {
        guard bytes > 0 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        lock.withLock {
            speedSamples.append((now, bytes))
            speedSamples.removeAll { now - $0.time > 2.5 }
        }
    }

    private func submitRead(
        box: SMBHandleBox,
        start: Int64,
        length: Int,
        priority: SMBReadPriority
    ) async throws -> Data {
        try await scheduler.submit(owner: readOwnerID, priority: priority, timeout: 30) {
            try box.handle.pread(offset: UInt64(start), length: length)
        }
    }

    /// 低量级诊断日志；-debugLog / -logDebug 时写入 Documents/ice-smb.log。
    private func diag(_ message: String) {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("-debugLog") || arguments.contains("-logDebug") else { return }
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(stamp)] \(message)\n"
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ice-smb.log")
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if size > 4 * 1024 * 1024 {
            try? FileManager.default.removeItem(at: url)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: url, options: .atomic)
        }
    }

    /// FFmpeg 已确定新的绝对字节位置。先判断是否命中连续缓存：
    /// 命中只移动播放头；回看窗口附近保留重叠段；完全未命中才丢弃前向窗口。
    /// 必须同步返回，不能阻塞 AVIO 线程。
    func seekWillChange(to offset: Int64) {
        guard priority == .playback else { return }
        let target = max(0, min(offset, lengthValue ?? offset))
        var old: Task<Void, Never>?
        var shouldSchedulePrefetch = false

        lock.lock()
        // 命中/未命中都要允许后续读取和预读；短读设置的 reachedEOF 不能跨 seek 保留。
        reachedEOF = false
        let cachedEnd = ring.contiguousEnd(from: target)
        let windowEnd = max(readHead, max(prefetchHead, playhead))
        let kind = seekCacheEnabled
            ? SMBSeekClassifier.classify(
                target: target,
                cachedEnd: cachedEnd,
                windowStart: windowStart,
                windowEnd: windowEnd,
                chunkSize: chunkSize
            )
            : .miss

        if kind == .cacheHit, seekCacheEnabled {
            // 命中时保留当前预读任务和在途块；取消后再重启会丢弃尚未写环的
            // 网络结果，并从相同偏移重复下载，直接违反 seek 缓存复用约定。
            playhead = target
            let anchors = SMBSeekClassifier.readAnchors(
                target: target,
                cachedEnd: cachedEnd,
                kind: kind
            )
            readHead = anchors.readHead
            prefetchHead = anchors.prefetchHead
            windowStart = max(0, target - backBudgetLocked())
            // 保留旧前向窗口与命中窗口的并集，不能因回退读头把仍在途的未来数据清掉。
            let keepTo = max(windowEnd, cachedEnd) + forwardBudgetLocked()
            ring.trim(
                keepFrom: windowStart,
                keepTo: keepTo,
                pinHeaderBytes: headerPinBytes
            )
            lastSeekHit = true
            seekHitTotal += 1
            updateRetentionLocked()
            shouldSchedulePrefetch = prefetchEnabled && !prefetchActive
            lock.unlock()
            // 没有活动任务时才补缺口；活动任务继续写原前向窗口，不再重复裁剪。
            if shouldSchedulePrefetch {
                schedulePrefetch(after: target)
            }
            diag(
                "seek hit target=\(target) cachedEnd=\(cachedEnd) "
                    + "readHead=\(readHead) prefetchHead=\(prefetchHead)"
            )
            return
        }

        prefetchGeneration += 1
        old = prefetchTask
        prefetchTask = nil
        prefetchActive = false
        playhead = target
        readHead = target
        prefetchHead = target
        reachedEOF = false
        windowStart = max(0, target - backBudgetLocked())
        if seekCacheEnabled {
            ring.trim(keepFrom: windowStart, keepTo: target + forwardBudgetLocked(), pinHeaderBytes: headerPinBytes)
        } else {
            ring.reset()
        }
        ringResetTotal += 1
        lastSeekHit = false
        seekMissTotal += 1
        updateRetentionLocked()
        lock.unlock()

        old?.cancel()
        diag(
            "seek \(kind) target=\(target) reset=\(ringResetTotal) "
                + "windowStart=\(windowStart) mode=\(seekCacheEnabled ? "cache" : "legacy")"
        )
    }

    private func schedulePrefetch(after end: Int64) {
        guard priority == .playback else { return }
        guard !lock.withLock({ closed || reachedEOF || !prefetchEnabled }) else { return }

        var previous: Task<Void, Never>?
        var generation = 0
        var start: Int64 = 0
        var capacity = 0
        lock.lock()
        // 正常情况下读头只前进；只有没有显式 seek 通知的异常回退才把锚点拉回。
        if readHead >= 0, end + Int64(chunkSize) < readHead {
            readHead = end
        } else {
            readHead = max(readHead, end)
        }
        prefetchHead = max(prefetchHead, ring.contiguousEnd(from: max(0, readHead)))
        updateRetentionLocked()
        let keepTo = max(playhead, readHead) + forwardBudgetLocked()
        ring.trim(keepFrom: windowStart, keepTo: keepTo, pinHeaderBytes: headerPinBytes)
        // 供给危险时只更新读头/缓冲统计，不启动新的预读任务。
        if prefetchActive || supplyLow {
            lock.unlock()
            return
        }
        previous = prefetchTask
        prefetchTask = nil
        prefetchActive = true
        prefetchGeneration += 1
        generation = prefetchGeneration
        start = aligned(max(readHead, end))
        // 预读只填前向预算，给回看窗口留空间；再留 8 个块的余量，
        // 避免预读把当前读位置的块挤掉导致绿条瞬间归零。
        let forwardChunks = Int(forwardBudgetLocked() / Int64(chunkSize))
        capacity = max(1, min(ring.capacity - 8, max(8, forwardChunks) - 8))
        lock.unlock()

        previous?.cancel()
        startPrefetch(from: start, capacity: capacity, generation: generation)
    }

    /// 从指定偏移开始预读；seek 路径与正常播放路径共用。
    /// 取消或 generation 变化时立即停，旧任务晚返回也不能写入新窗口。
    private func startPrefetch(from start: Int64, capacity: Int, generation: Int) {
        let source = self
        diag("prefetch start=\(start) capacity=\(capacity) gen=\(generation)")
        let task = Task.detached(priority: .utility) { [weak source] in
            guard let source else { return }
            var next = start
            var stored = 0
            var stop = "capacity"
            for _ in 0..<capacity {
                if Task.isCancelled { stop = "cancelled"; break }
                if source.isSupplyLow() { stop = "supply-low"; break }
                if source.prefetchGenerationIsCurrent(generation) == false {
                    stop = "generation"
                    break
                }
                if let length = source.length, next >= length { stop = "eof"; break }
                if source.ring.containsChunk(at: next) {
                    next += Int64(source.chunkSize)
                    continue
                }
                // 预读让位于播放读：否则 1MB 预读会插在音频/视频小读之前，
                // 高码率 4K 上会把音频队列拖空，表现成 seek 后反复缓冲。
                guard let data = try? await source.fetchChunk(at: next, priority: .enumeration) else {
                    stop = "fetch-failed"
                    break
                }
                if data.isEmpty { stop = "empty"; break }
                source.storePrefetched(data, at: next, generation: generation)
                stored += 1
                if stored % 16 == 0 {
                    source.diag("prefetch progress next=\(next) stored=\(stored) gen=\(generation)")
                }
                if data.count < source.chunkSize { stop = "short"; break }
                next += Int64(source.chunkSize)
            }
            source.diag("prefetch stop=\(stop) next=\(next) stored=\(stored) gen=\(generation)")
            source.finishPrefetch(generation: generation)
        }
        lock.withLock {
            if prefetchGeneration == generation {
                prefetchTask = task
            } else {
                task.cancel()
            }
        }
    }

    private func prefetchGenerationIsCurrent(_ generation: Int) -> Bool {
        lock.withLock { prefetchGeneration == generation }
    }

    private func isSupplyLow() -> Bool {
        lock.withLock { supplyLow }
    }

    /// 只有同一代预读任务才能写入：seek 后旧任务即使刚从 SMB 返回，也不能污染新窗口。
    private func storePrefetched(_ data: Data, at start: Int64, generation: Int) {
        lock.withLock {
            guard prefetchGeneration == generation else { return }
            ring.store(data, at: start)
            prefetchHead = max(prefetchHead, ring.contiguousEnd(from: max(0, readHead)))
        }
    }

    private func finishPrefetch(generation: Int) {
        lock.withLock {
            if prefetchGeneration == generation {
                prefetchActive = false
                prefetchTask = nil
            }
        }
    }

    private func backBudgetLocked() -> Int64 {
        let normal = retainBackBytes > 0 ? retainBackBytes : Int64(chunkSize) * 8
        return isBudgetReducedLocked ? min(normal, Int64(chunkSize) * 8) : normal
    }

    private func forwardBudgetLocked() -> Int64 {
        let capacityBytes = Int64(ring.capacity) * Int64(chunkSize)
        let normal = max(Int64(chunkSize) * 8, capacityBytes - backBudgetLocked())
        return isBudgetReducedLocked ? min(normal, 64 << 20) : normal
    }

    /// 内存警告是永久降级，退后台是临时降级；两者都走同一档预算。
    private var isBudgetReducedLocked: Bool { memoryPressureLimited || budgetReduced }

    private func updateRetentionLocked() {
        windowStart = max(0, playhead - backBudgetLocked())
        let end = playhead + forwardBudgetLocked()
        ring.setRetentionWindow(start: windowStart, focus: playhead, end: end)
    }
}

