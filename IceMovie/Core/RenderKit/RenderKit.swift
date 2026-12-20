import AVFAudio
import Foundation
import IceCore

/// 渲染与播放时钟模块入口占位。
/// 负责显示层、音频输出、主时钟与音画同步（design.md D2 / D3）。
public enum RenderKit {
    public static let version = "0.1.0"
}

/// App 前后台运行态快照，供 RenderKit 初始化后台播放/恢复逻辑读取，
/// 不依赖 UIKit 主 actor，也不依赖 App 目标中的生命周期观察器。
public enum PlaybackAppState {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _isInBackground = false

    public static var isInBackground: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _isInBackground
        }
        set {
            lock.lock()
            _isInBackground = newValue
            lock.unlock()
        }
    }
}

/// 播放与 Live Photo 共用的音频会话活动计数（纯值类型）。
/// 只负责计数和「是否跨越 0 边界」的状态迁移，方便单测，不直接触碰 AVAudioSession。
struct PlaybackAudioSessionActivityCounter: Sendable {
    private(set) var activeCount = 0

    /// 返回 (新计数, 是否从 0→1)。
    mutating func begin() -> (count: Int, activated: Bool) {
        activeCount += 1
        return (activeCount, activeCount == 1)
    }

    /// 返回 (新计数, 是否从 1→0)。
    mutating func end() -> (count: Int, deactivated: Bool) {
        activeCount = max(0, activeCount - 1)
        return (activeCount, activeCount == 0)
    }

    /// 清零；返回此前是否存在活动使用者。
    mutating func reset() -> Bool {
        let hadActive = activeCount > 0
        activeCount = 0
        return hadActive
    }
}

/// 音频会话活动计数：播放引擎与 Live Photo 共用。
/// 最后一个使用者结束时在后台串行队列停用会话；重新播放时重新激活。
public enum PlaybackAudioSessionController {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var activity = PlaybackAudioSessionActivityCounter()
    private static let transitionQueue = DispatchQueue(
        label: "com.wangzicheng.icemovie.audio-session",
        qos: .utility
    )

    public static var activeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return activity.activeCount
    }

    /// 配置 category 但不激活，适合 App 启动时调用。
    public static func configure() async throws {
        try await enqueue {
            try Self.applyCategory()
        }
    }

    /// 不计数直接激活（兼容旧入口/诊断）。
    public static func activateNow() async throws {
        try await enqueue {
            try Self.applyCategory()
            try AVAudioSession.sharedInstance().setActive(true)
        }
    }

    public static func deactivateNow() async throws {
        try await enqueue {
            try AVAudioSession.sharedInstance().setActive(
                false,
                options: [.notifyOthersOnDeactivation]
            )
        }
    }

    @discardableResult
    public static func begin() -> Int {
        lock.lock()
        let transition = activity.begin()
        lock.unlock()
        if transition.activated {
            transitionQueue.async {
                guard Self.activeCount > 0 else { return }
                do {
                    try Self.applyCategory()
                    try AVAudioSession.sharedInstance().setActive(true)
                } catch {
                    Log.error(.render, "音频会话激活失败：\(error.localizedDescription)")
                }
            }
        }
        return transition.count
    }

    @discardableResult
    public static func end() -> Int {
        lock.lock()
        let transition = activity.end()
        lock.unlock()
        if transition.deactivated {
            transitionQueue.async {
                guard Self.activeCount == 0 else { return }
                do {
                    try AVAudioSession.sharedInstance().setActive(
                        false,
                        options: [.notifyOthersOnDeactivation]
                    )
                    Log.info(.render, "音频会话已停用（无活动播放/Live Photo）")
                } catch {
                    Log.error(.render, "音频会话停用失败：\(error.localizedDescription)")
                }
            }
        }
        return transition.count
    }

    /// 断开连接/异常兜底：清零计数并后台停用会话。
    public static func reset() {
        lock.lock()
        let hadActive = activity.reset()
        lock.unlock()
        guard hadActive else { return }
        transitionQueue.async {
            guard Self.activeCount == 0 else { return }
            try? AVAudioSession.sharedInstance().setActive(
                false,
                options: [.notifyOthersOnDeactivation]
            )
        }
    }

    private static func applyCategory() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .moviePlayback, options: [])
    }

    private static func enqueue<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            transitionQueue.async {
                continuation.resume(with: Result { try work() })
            }
        }
    }
}
