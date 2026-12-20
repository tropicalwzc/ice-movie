import Darwin
import IceCore
import UIKit

/// 全局屏幕方向锁。
///
/// iPhone：媒体库保持竖屏，进入全屏视频时切到横屏（即使系统开了方向锁定），
/// 退出播放回到竖屏。iPad：始终跟随系统。
final class AppDelegate: NSObject, UIApplicationDelegate {
    private var memoryTrimObservers: [NSObjectProtocol] = []

    /// 进程级 `SIGPIPE` 防护。
    ///
    /// libsmb2 直接创建 POSIX socket 并用 `writev` 写入；对端关闭或重置连接后继续写会
    /// 触发 `SIGPIPE`，默认处置是直接终止进程且 CrashReporter 不生成普通 `.ips`。
    /// 长后台回来时旧 SMB socket 几乎必然已失效，这里忽略信号让 `writev` 返回 `EPIPE`，
    /// 由 SMB 错误路径触发重连。socket 层同时设置了 `SO_NOSIGPIPE`（见 AMSMB2 patch 0005）。
    static func installSignalSafety() {
        signal(SIGPIPE, SIG_IGN)
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        Self.installSignalSafety()
        ThumbnailPrewarmBackground.register()
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-debugLog") || arguments.contains("-logDebug") {
            Log.minimumLevel = .debug
            Log.enableFileLogging()
        }
        LifecycleHeartbeat.setInitialAppBackgroundState(
            UIApplication.shared.applicationState == .background
        )
        // 冷启动先算「距上次存活」的间隔：被系统在后台回收的退出没有任何
        // 崩溃日志，这个间隔是区分「回前台时崩溃」与「后台被回收」的唯一证据。
        LifecycleHeartbeat.noteLaunchAndLog()
        LifecycleHeartbeat.startAliveLoop()
        installMemoryTrimObservers()
        return true
    }

    /// 退后台是唯一「系统可能直接 jetsam、且不给内存警告」的时机：
    /// 后台音频让进程继续存活，播放预读环/视频解码队列/封面缓存都会一直占着内存。
    /// 这里统一广播一次收缩，各模块只清内存、不动落盘数据。
    ///
    /// **不能用 `applicationDidEnterBackground(_:)`**：本 App 的 Info.plist 声明了
    /// `UIApplicationSceneManifest`，UIKit 会把生命周期交给 scene，
    /// `applicationDidEnterBackground` / `applicationWillEnterForeground` /
    /// `applicationDidReceiveMemoryWarning` 这些 delegate 回调都不会被调用
    /// （真机实测：退后台后播放照常继续，回调一次也没触发）。
    /// 对应的 `UIApplication.*Notification` 在有无 scene 时都会发出，因此改用通知。
    private func installMemoryTrimObservers() {
        let center = NotificationCenter.default
        memoryTrimObservers.append(
            center.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: .main
            ) { _ in
                Self.postTrim(reason: .didEnterBackground, label: "退后台")
            }
        )
        memoryTrimObservers.append(
            center.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification,
                object: nil,
                queue: .main
            ) { _ in
                Self.postTrim(reason: .memoryWarning, label: "内存警告")
            }
        )
    }

    private static func postTrim(reason: MemoryTrimReason, label: String) {
        let before = MemoryFootprint.currentMB
        MemoryTrim.post(reason: reason)
        Log.notice(
            .app,
            "\(label)：已广播内存收缩 原因=\(reason.rawValue) "
                + "收缩前=\(MemoryFootprint.label(before)) "
                + "收缩后=\(MemoryFootprint.label(MemoryFootprint.currentMB))"
        )
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var storedMask: UIInterfaceOrientationMask = .all

    static var orientationMask: UIInterfaceOrientationMask {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedMask
        }
        set {
            lock.lock()
            storedMask = newValue
            lock.unlock()
        }
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        Self.orientationMask
    }
}
