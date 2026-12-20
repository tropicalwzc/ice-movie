import AVFAudio
import Foundation
import RenderKit

/// 播放所需的后台音频会话配置。
///
/// 在 App 启动时配置 category；播放引擎/Live Photo 通过活动计数 `begin/end`
/// 控制会话激活，最后一个结束时后台停用，重新播放时再激活。
/// `setActive` 在切换路由或抢占其他 App 的音频时可能阻塞上百毫秒，
/// 因此由 RenderKit 的串行后台队列执行，避免卡住主线程。
enum PlaybackAudioSession {
    static var activeCount: Int { PlaybackAudioSessionController.activeCount }

    static func configure() async throws {
        try await PlaybackAudioSessionController.configure()
    }

    /// 保留旧 API：直接激活（不增加活动计数）。
    static func activate() async throws {
        try await PlaybackAudioSessionController.activateNow()
    }

    static func deactivate() async throws {
        try await PlaybackAudioSessionController.deactivateNow()
    }

    @discardableResult
    static func begin() -> Int {
        PlaybackAudioSessionController.begin()
    }

    @discardableResult
    static func end() -> Int {
        PlaybackAudioSessionController.end()
    }

    static func reset() {
        PlaybackAudioSessionController.reset()
    }
}
