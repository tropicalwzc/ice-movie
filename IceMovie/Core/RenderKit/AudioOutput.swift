import AVFAudio
import DemuxKit
import Foundation
import IceCore

public enum RenderKitError: LocalizedError, Sendable {
    case audioFormatUnavailable
    case audioEngineFailed(String)

    public var errorDescription: String? {
        switch self {
        case .audioFormatUnavailable: "无法创建音频输出格式"
        case .audioEngineFailed(let detail): "音频引擎启动失败：\(detail)"
        }
    }
}

/// 音频输出：`AVAudioEngine` + `AVAudioPlayerNode`，中间串一个 `AVAudioUnitTimePitch` 做变速。
///
/// 输入统一为 48 kHz 立体声 Float32 交织样本（`AudioDecoder` 的规范化输出），
/// 这里只做「交织 → 平面」的搬运，不再重采样。设备采样率交给引擎的混音器处理。
///
/// 所有引擎/节点调用由 `operationLock` 串行化；媒体服务重置或丢失后节点可整体重建。
public final class AudioOutput: @unchecked Sendable {
    public struct Metrics: Sendable {
        public var scheduledBuffers = 0
        public var playedBuffers = 0
        public var scheduledFrames: Int64 = 0
        public var contentGaps = 0
        public var lateSchedules = 0
        public var maxLateMilliseconds = 0
        public var firstSampleTime: Int64 = 0
        /// 音频领先量达到硬上限后拒绝排入的缓冲数。
        public var droppedForAheadLimit = 0
    }

    /// 已排入但尚未播放的音频硬上限。播放泵在此之前就应停止读包，
    /// 这里作为最后一道内存与延迟边界。
    public static let maxBufferedAheadSeconds: Double = 15.0

    public let format: AVAudioFormat

    private var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    private var timePitch = AVAudioUnitTimePitch()
    private let operationLock = NSRecursiveLock()
    private let lock = NSLock()

    /// 首个排入缓冲对应的媒体时间。
    private var anchorContentTime: Double?
    /// 已排入数据的媒体结束时间。
    private var scheduledEnd: Double?
    /// 最近一次能从 playerTime 读到的播放位置；暂停/重置后 playerTime 可能失效。
    private var lastPlayedContentTime: Double?
    private var stats = Metrics()
    private var started = false
    private var stopped = false
    private var engineNeedsRebuild = false
    private var resumeAfterRebuild = false
    private var rate: Float = 1
    private var volume: Float = 1
    /// 当前播放锚点下的 sampleTime 基线；seek/stop 后会重置。
    private var sampleBaselineSet = false
    private var mediaObservers: [NSObjectProtocol] = []

    public init() throws {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: AudioFormatSpec.sampleRate,
            channels: AudioFormatSpec.channels,
            interleaved: false
        ) else {
            throw RenderKitError.audioFormatUnavailable
        }
        self.format = format

        attachNodesLocked()
        engine.prepare()
        do {
            try engine.start()
        } catch {
            throw RenderKitError.audioEngineFailed(error.localizedDescription)
        }
        started = true
        let device = engine.outputNode.outputFormat(forBus: 0)
        Log.info(
            .render,
            "音频引擎就绪 输入=\(Int(format.sampleRate))Hz/\(format.channelCount)ch "
                + "设备=\(Int(device.sampleRate))Hz/\(device.channelCount)ch"
        )
        installMediaServiceObservers()
    }

    deinit {
        // deinit 可能发生在主线程（关闭播放/页面释放）；不在释放线程同步等
        // AVAudioEngine.stop / 音频路由切换的阻塞清理。把 engine/player 保留到
        // 后台停止完成，通知观察者同步移除。
        let observers = mediaObservers
        mediaObservers.removeAll()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        let engine = self.engine
        let player = self.player
        Task.detached(priority: .utility) {
            player.stop()
            engine.stop()
        }
    }

    // MARK: - 排入

    public func setVolume(_ value: Float) {
        let clamped = min(max(value, 0), 1)
        operationLock.lock()
        volume = clamped
        if !stopped {
            engine.mainMixerNode.outputVolume = clamped
        }
        operationLock.unlock()
    }

    /// 排入一段解码后的音频。`pts` 用于检测内容断层与推算时钟锚点。
    public func enqueue(_ audio: DecodedAudio) {
        guard audio.frameCount > 0,
              let buffer = AVAudioPCMBuffer(
                  pcmFormat: format,
                  frameCapacity: AVAudioFrameCount(audio.frameCount)
              ) else { return }

        buffer.frameLength = AVAudioFrameCount(audio.frameCount)
        let channels = Int(format.channelCount)
        if let destination = buffer.floatChannelData {
            for channel in 0..<channels {
                let target = destination[channel]
                for index in 0..<audio.frameCount {
                    target[index] = audio.samples[index * channels + channel]
                }
            }
        }

        operationLock.lock()
        defer { operationLock.unlock() }
        guard started, !stopped else { return }
        if engineNeedsRebuild {
            guard rebuildEngineLocked() else { return }
        }
        if resumeAfterRebuild {
            resumeAfterRebuild = false
            player.play()
        }
        if !engine.isRunning {
            try? AVAudioSession.sharedInstance().setActive(true)
            engine.prepare()
            do {
                try engine.start()
            } catch {
                engineNeedsRebuild = true
                Log.error(.render, "音频引擎恢复失败：\(error.localizedDescription)")
                return
            }
        }

        let playedBefore = currentPlayedContentTimeLocked()
        // AVAudioPlayerNode 的方法会取引擎内部锁；必须在拿 state lock 之前读取，
        // 保持 operationLock → player 引擎锁 → state lock 的统一锁序。
        let isPlaying = player.isPlaying
        lock.lock()
        if let end = scheduledEnd, let anchor = anchorContentTime {
            let position = playedBefore ?? lastPlayedContentTime ?? anchor
            let newEnd = max(end, audio.pts) + audio.duration
            if newEnd - position > Self.maxBufferedAheadSeconds + 0.001 {
                stats.droppedForAheadLimit += 1
                let dropped = stats.droppedForAheadLimit
                lock.unlock()
                if dropped == 1 || dropped % 100 == 0 {
                    Log.notice(
                        .render,
                        "音频领先超上限，拒绝排入 领先=\(fmt(newEnd - position))s 累计=\(dropped)"
                    )
                }
                return
            }
            if audio.pts - end > 0.05 {
                stats.contentGaps += 1
                Log.error(
                    .render,
                    "音频内容断层 上次结束=\(fmt(end))s 本次起点=\(fmt(audio.pts))s"
                )
            }
            // 只有真正在播放时才可能欠载：起播前的预缓冲阶段没有消费者，
            // 缓冲短是正常的，不能算作供给滞后。
            if isPlaying {
                let ahead = end - (playedBefore ?? anchor)
                if ahead < 0.05 {
                    let late = Int((0.05 - ahead) * 1000)
                    stats.lateSchedules += 1
                    stats.maxLateMilliseconds = max(stats.maxLateMilliseconds, late)
                    Log.error(.render, "音频供给滞后 \(late)ms，可能听到断续")
                }
            }
        }
        if anchorContentTime == nil {
            anchorContentTime = max(0, audio.pts)
        }
        scheduledEnd = max(scheduledEnd ?? audio.pts, audio.pts) + audio.duration
        stats.scheduledBuffers += 1
        stats.scheduledFrames += Int64(audio.frameCount)
        lock.unlock()

        player.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { self.stats.playedBuffers += 1 }
        }
    }

    // MARK: - 控制

    public func play() {
        operationLock.lock()
        defer { operationLock.unlock() }
        guard started, !stopped else { return }
        if engineNeedsRebuild {
            guard rebuildEngineLocked() else { return }
        }
        resumeAfterRebuild = false
        // 来电/路由切换后 AVAudioEngine 可能被系统停掉；仅 player.play() 不会重新起引擎。
        if !engine.isRunning {
            // 中断结束恢复时系统不一定会自动重新激活会话，先补一次 setActive。
            try? AVAudioSession.sharedInstance().setActive(true)
            engine.prepare()
            do {
                try engine.start()
            } catch {
                Log.error(.render, "音频引擎恢复失败：\(error.localizedDescription)")
                return
            }
        }
        player.play()
    }

    public func pause() {
        operationLock.lock()
        defer { operationLock.unlock() }
        guard started, !stopped else { return }
        player.pause()
    }

    /// 停止并清空已排入的数据，为跳转后的新位置重置时间锚点。
    public func reset() {
        operationLock.lock()
        defer { operationLock.unlock() }
        guard started, !stopped else { return }
        // 先停播放器（会取引擎锁），再清自己的状态，保持统一锁序。
        player.stop()
        resumeAfterRebuild = false
        lock.withLock {
            anchorContentTime = nil
            scheduledEnd = nil
            lastPlayedContentTime = nil
            sampleBaselineSet = false
            stats.firstSampleTime = 0
        }
    }

    /// 显式停止并释放引擎；重复调用安全，之后不再接受排入或播放。
    public func stop() {
        operationLock.lock()
        guard started, !stopped else {
            operationLock.unlock()
            return
        }
        stopLocked()
        let observers = mediaObservers
        mediaObservers.removeAll()
        operationLock.unlock()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// 播放速率。1.0 为原速，范围 0.5–2.0。
    public func setRate(_ rate: Float) {
        let clamped = min(max(rate, 0.5), 2.0)
        operationLock.lock()
        self.rate = clamped
        if !stopped {
            timePitch.rate = clamped
        }
        operationLock.unlock()
        Log.info(.render, "播放速率=\(String(format: "%.2f", clamped))")
    }

    // MARK: - 时钟

    /// 音频渲染位置换算出的媒体时间；未在播放或尚无排入数据时返回 nil。
    public var playedContentTime: Double? {
        operationLock.lock()
        defer { operationLock.unlock() }
        guard started, !stopped else { return nil }
        return currentPlayedContentTimeLocked()
    }

    /// 音频时钟换算；`baseline` 是当前锚点下 player node 的首个 sampleTime。
    static func playedTime(
        anchor: Double,
        sampleTime: Int64,
        baseline: Int64,
        sampleRate: Double
    ) -> Double {
        guard sampleRate > 0 else { return anchor }
        return anchor + Double(max(0, sampleTime - baseline)) / sampleRate
    }

    /// 注意：调用方必须持有 `operationLock`，且不能持有 state `lock`。
    /// `AVAudioPlayerNode` 的方法会取引擎内部的锁，而重置路径是「引擎锁、后本对象锁」，
    /// 若这里持 state lock 调用就会形成锁序反转，之前正是它让拉流线程卡死在跳转里。
    private func currentPlayedContentTimeLocked() -> Double? {
        guard let nodeTime = player.lastRenderTime,
              let playerTime = player.playerTime(forNodeTime: nodeTime),
              playerTime.sampleRate > 0 else { return nil }

        lock.lock()
        defer { lock.unlock() }
        guard let anchor = anchorContentTime else { return nil }
        // playerTime.sampleTime 是节点自开始以来的绝对采样数；seek 后
        // stop/play 不一定把它清零。必须减去当前锚点的第一帧基线，
        // 否则一次 seek 会把音频时钟直接跳前几十秒，视频跟着主时钟一起错位。
        if !sampleBaselineSet {
            sampleBaselineSet = true
            stats.firstSampleTime = playerTime.sampleTime
        }
        let played = Self.playedTime(
            anchor: anchor,
            sampleTime: playerTime.sampleTime,
            baseline: stats.firstSampleTime,
            sampleRate: playerTime.sampleRate
        )
        lastPlayedContentTime = played
        return played
    }

    /// 尚有多少秒数据排在播放位置之后。
    public var bufferedAhead: Double {
        operationLock.lock()
        defer { operationLock.unlock() }
        guard started, !stopped else { return 0 }
        let played = currentPlayedContentTimeLocked()
        return lock.withLock {
            guard let end = scheduledEnd else { return 0 }
            let position = played ?? lastPlayedContentTime ?? anchorContentTime ?? 0
            return min(Self.maxBufferedAheadSeconds, max(0, end - position))
        }
    }

    public var metrics: Metrics {
        lock.withLock { stats }
    }

    // MARK: - 内部

    private func attachNodesLocked() {
        engine.attach(player)
        engine.attach(timePitch)
        engine.connect(player, to: timePitch, format: format)
        engine.connect(timePitch, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = volume
        timePitch.rate = rate
    }

    private func stopLocked() {
        guard started, !stopped else {
            stopped = true
            return
        }
        stopped = true
        resumeAfterRebuild = false
        player.stop()
        engine.stop()
        lock.withLock {
            anchorContentTime = nil
            scheduledEnd = nil
            lastPlayedContentTime = nil
            sampleBaselineSet = false
            stats.firstSampleTime = 0
        }
    }

    /// 丢弃失效引擎并重建节点。调用方必须持有 `operationLock`。
    private func rebuildEngineLocked() -> Bool {
        engine.stop()
        let newEngine = AVAudioEngine()
        let newPlayer = AVAudioPlayerNode()
        let newPitch = AVAudioUnitTimePitch()
        newEngine.attach(newPlayer)
        newEngine.attach(newPitch)
        newEngine.connect(newPlayer, to: newPitch, format: format)
        newEngine.connect(newPitch, to: newEngine.mainMixerNode, format: format)
        newEngine.mainMixerNode.outputVolume = volume
        newPitch.rate = rate
        newEngine.prepare()
        engine = newEngine
        player = newPlayer
        timePitch = newPitch
        lock.withLock {
            anchorContentTime = nil
            scheduledEnd = nil
            lastPlayedContentTime = nil
            sampleBaselineSet = false
            stats.firstSampleTime = 0
        }
        do {
            try newEngine.start()
            engineNeedsRebuild = false
            Log.notice(.render, "音频引擎已重建")
            return true
        } catch {
            engineNeedsRebuild = true
            Log.error(.render, "音频引擎重建启动失败：\(error.localizedDescription)")
            return false
        }
    }

    private func installMediaServiceObservers() {
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            AVAudioSession.mediaServicesWereResetNotification,
            AVAudioSession.mediaServicesWereLostNotification,
        ]
        for name in names {
            mediaObservers.append(
                center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                    self?.handleMediaServicesEvent(reset: name == AVAudioSession.mediaServicesWereResetNotification)
                }
            )
        }
    }

    private func handleMediaServicesEvent(reset: Bool) {
        operationLock.lock()
        guard started, !stopped else {
            operationLock.unlock()
            return
        }
        let wasPlaying = player.isPlaying
        engine.stop()
        if reset {
            let rebuilt = rebuildEngineLocked()
            if rebuilt {
                if wasPlaying { player.play() }
            } else if wasPlaying {
                resumeAfterRebuild = true
            }
            Log.notice(
                .render,
                "音频媒体服务重置：已重建 播放中=\(wasPlaying) 成功=\(rebuilt)"
            )
        } else {
            engineNeedsRebuild = true
            resumeAfterRebuild = wasPlaying
            lock.withLock {
                anchorContentTime = nil
                scheduledEnd = nil
                lastPlayedContentTime = nil
                sampleBaselineSet = false
                stats.firstSampleTime = 0
            }
            Log.notice(.render, "音频媒体服务丢失：标记待重建 播放中=\(wasPlaying)")
        }
        operationLock.unlock()
    }

    private func fmt(_ value: Double) -> String {
        String(format: "%.3f", value)
    }
}
