import AVFoundation
import AVKit
import IceCore

/// 用 `AVSampleBufferDisplayLayer` 作为内容源的画中画控制器。
///
/// 进入画中画后由系统提供播放/暂停、快进快退与关闭按钮；
/// 这里把这些操作转回 `PlaybackEngine`，播放管线与字幕时间轴保持不变。
@MainActor
public final class PictureInPictureCoordinator: NSObject {
    public private(set) var isSupported: Bool
    public private(set) var isEnabled = false
    public private(set) var isActive = false
    public private(set) var lastError: String?
    public var onStateChange: ((Bool) -> Void)?

    /// 弱持有：这个协调器挂在 SwiftUI 的 @State 里，视图状态一旦被系统缓存，
    /// 强持有会把引擎和它的预读缓冲一起钉住（跨文件播放时逐会话泄漏）。
    /// 只在 init 赋值、之后不可变；PlaybackEngine 是 @unchecked Sendable，
    /// play/pause/seek/时钟读取均有锁保护，画中画回调线程可直接访问。
    nonisolated(unsafe) private weak var engine: PlaybackEngine?
    private weak var layer: AVSampleBufferDisplayLayer?
    private var controller: AVPictureInPictureController?

    private final class WeakCoordinator {
        weak var value: PictureInPictureCoordinator?
        init(_ value: PictureInPictureCoordinator) { self.value = value }
    }

    private static var registry: [WeakCoordinator] = []

    public init(engine: PlaybackEngine) {
        self.engine = engine
        self.isSupported = AVPictureInPictureController.isPictureInPictureSupported()
        super.init()
        Log.debug(.render, "画中画支持=\(isSupported)")
    }

    /// 关闭播放/切换文件时立即解绑该引擎关联的全部画中画控制器，
    /// 不等待可能被系统延迟 dismiss 的 SwiftUI 视图 onDisappear。
    public static func teardownAll(for engine: PlaybackEngine) {
        registry.removeAll { $0.value == nil }
        let matches = registry.compactMap(\.value).filter { $0.engine === engine }
        for coordinator in matches {
            coordinator.teardown()
        }
        registry.removeAll { box in
            guard let value = box.value else { return true }
            return value.engine === engine
        }
    }

    deinit {
        // 协调器强持有 engine；若它不释放，切文件时每个会话都会连带泄漏引擎。
        Log.debug(.render, "画中画协调器释放")
    }

    /// 显示层创建后调用。控制器在第一次绑定后创建，之后由系统在退后台时自动进入。
    public func bind(layer: AVSampleBufferDisplayLayer) {
        if !PictureInPictureCoordinator.registry.contains(where: { $0.value === self }) {
            PictureInPictureCoordinator.registry.removeAll { $0.value == nil }
            PictureInPictureCoordinator.registry.append(WeakCoordinator(self))
        }
        if self.layer !== layer {
            // 切换显示层（旋转重建/全屏切换）必须先拆掉旧控制器与 ContentSource，
            // 否则旧显示层与解码会话会被继续强持有。
            destroyController()
            self.layer = layer
        }
        createControllerIfNeeded()
    }

    /// 拆除控制器与 ContentSource；清 delegate 阻止迟到回调进入旧会话。
    private func destroyController() {
        let previous = controller
        controller = nil
        previous?.delegate = nil
        // 覆盖 active 与 starting 等非 active 状态：即使尚未 active 也请求停止。
        previous?.stopPictureInPicture()
        if isActive {
            isActive = false
            engine?.setPictureInPictureActive(false)
            onStateChange?(false)
        }
    }

    /// 播放页消失时调用：释放控制器与显示层引用。
    ///
    /// 协调器本体挂在 SwiftUI 的 `@State` 上，可能比播放会话活得久；
    /// 而 `AVPictureInPictureController.ContentSource` 会强持有显示层，
    /// 不主动拆掉的话每切一个文件就多压一个 VideoToolbox 解码会话在进程里，
    /// 累积到第 8 个左右，10-bit H.264（软解路径）就会开始持续解码失败。
    public func teardown() {
        destroyController()
        layer = nil
        PictureInPictureCoordinator.registry.removeAll { box in
            box.value == nil || box.value === self
        }
        engine?.setPictureInPictureActive(false)
        engine?.setPictureInPictureArmed(false)
    }

    /// 设置页开关：默认关闭；关闭时停止正在进行的画中画并**销毁控制器**。
    ///
    /// 不能只把 `canStartPictureInPictureAutomaticallyFromInline` 置 false：
    /// 只要 `AVPictureInPictureController` 仍挂在播放中的 `AVSampleBufferDisplayLayer` 上，
    /// 退后台时系统仍会自动拉起画中画（真机实测：开关=关、自动进入=否，
    /// 退后台仍出现 `SBPIPContainerViewController` / “画中画已开始”）。
    /// 因此关闭时必须把控制器从显示层上摘掉；开启时再按需重建。
    public func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        if enabled {
            createControllerIfNeeded()
            controller?.canStartPictureInPictureAutomaticallyFromInline = true
            engine?.setPictureInPictureArmed(controller != nil)
        } else {
            destroyController()
            engine?.setPictureInPictureActive(false)
            engine?.setPictureInPictureArmed(false)
        }
        Log.info(.render, "画中画开关=\(enabled ? "开" : "关")")
    }

    public func toggle() {
        guard isEnabled else {
            lastError = "画中画已在设置中关闭"
            Log.notice(.render, "画中画不可用：设置中未开启")
            return
        }
        createControllerIfNeeded()
        guard let controller else {
            lastError = isSupported ? "画中画控制器尚未就绪" : "当前设备不支持画中画"
            Log.error(.render, "画中画不可用：\(lastError ?? "")")
            return
        }

        if controller.isPictureInPictureActive {
            controller.stopPictureInPicture()
        } else if controller.isPictureInPicturePossible {
            Log.info(.render, "请求进入画中画")
            controller.startPictureInPicture()
        } else {
            lastError = "当前画面尚不可进入画中画"
            Log.notice(.render, "画中画不可用：possible=false active=\(controller.isPictureInPictureActive)")
        }
    }

    public func invalidatePlaybackState() {
        controller?.invalidatePlaybackState()
    }

    private func createControllerIfNeeded() {
        guard isEnabled, controller == nil, isSupported, let layer else { return }
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: layer,
            playbackDelegate: self
        )
        let created = AVPictureInPictureController(contentSource: source)
        created.delegate = self
        created.canStartPictureInPictureAutomaticallyFromInline = true
        controller = created
        engine?.setPictureInPictureArmed(true)
        Log.info(.render, "画中画控制器已创建 自动进入=是")
    }
}

extension PictureInPictureCoordinator: AVPictureInPictureSampleBufferPlaybackDelegate {
    /// AVKit 与 MediaPlayer 一样，不承诺回调线程；画中画的控制回调恰恰发生在
    /// 退后台/回前台/锁屏操作时。这些方法若继承 @MainActor 隔离，AVKit 从
    /// 后台队列回调就会命中 Swift 6 的动态隔离断言（SIGTRAP）——与前几轮
    /// 「回前台闪退」同一类崩溃。因此统一声明为 nonisolated：能同步返回的
    /// 方法直接读引擎（均有锁保护），改状态/调 AVKit 的动作转投主线程。
    nonisolated private func runOnMain(_ action: @escaping @MainActor () -> Void) {
        // 非隔离 AVKit 回调即使恰好在主线程也不保证处于 MainActor 隔离域，
        // 不能在动态隔离断言下使用 assumeIsolated；统一投递到主 actor。
        Task { @MainActor in action() }
    }

    /// AVKit 传入的控制器与完成闭包不是 Sendable；跨线程转投前装箱
    /// （与 BGTask 的 TaskBox 同一模式）。
    private struct PiPBox<T>: @unchecked Sendable {
        let value: T
    }

    nonisolated public func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {
        Log.info(.render, "画中画播放控制 playing=\(playing)")
        let controller = PiPBox(value: pictureInPictureController)
        runOnMain {
            if playing {
                self.engine?.play()
            } else {
                self.engine?.pause()
            }
            controller.value.invalidatePlaybackState()
        }
    }

    nonisolated public func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        let duration = CMTime(
            seconds: max(0, engine?.duration ?? 0),
            preferredTimescale: 600
        )
        return CMTimeRange(start: .zero, duration: duration)
    }

    nonisolated public func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        !(engine?.isPlaying ?? false)
    }

    nonisolated public func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {
        Log.debug(.render, "画中画尺寸 \(newRenderSize.width)x\(newRenderSize.height)")
    }

    nonisolated public func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        let target = (engine?.clock.currentTime ?? 0) + skipInterval.seconds
        Log.info(.render, "画中画跳转 \(String(format: "%.1f", skipInterval.seconds))s 目标=\(String(format: "%.1f", target))s")
        engine?.seek(to: target)
        let completion = PiPBox(value: completionHandler)
        runOnMain {
            completion.value()
        }
    }
}

extension PictureInPictureCoordinator: AVPictureInPictureControllerDelegate {
    nonisolated public func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Log.info(.render, "画中画即将开始")
    }

    nonisolated public func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        runOnMain {
            self.isActive = true
            self.engine?.setPictureInPictureActive(true)
            self.onStateChange?(true)
            Log.info(.render, "画中画已开始")
        }
    }

    nonisolated public func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: any Error
    ) {
        let detail = error.localizedDescription
        runOnMain {
            self.lastError = detail
            self.isActive = false
            self.engine?.setPictureInPictureActive(false)
            self.onStateChange?(false)
            Log.error(.render, "画中画启动失败：\(detail)")
        }
    }

    nonisolated public func pictureInPictureControllerWillStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Log.info(.render, "画中画即将停止")
    }

    nonisolated public func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        runOnMain {
            self.isActive = false
            self.engine?.setPictureInPictureActive(false)
            self.onStateChange?(false)
            Log.info(.render, "画中画已停止")
        }
    }

    nonisolated public func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        let completion = PiPBox(value: completionHandler)
        runOnMain {
            completion.value(true)
        }
    }
}
