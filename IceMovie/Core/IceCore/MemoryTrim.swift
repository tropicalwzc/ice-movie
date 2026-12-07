import Foundation

/// 触发内存收缩的原因。订阅方据此决定收缩到什么程度。
public enum MemoryTrimReason: String, Sendable {
    /// App 退到后台。进程可能因为后台音频/BGTask 继续存活，也可能直接被 jetsam；
    /// 系统不保证在后台派发内存警告，因此必须主动收缩一次。
    case didEnterBackground
    /// 系统内存警告。
    case memoryWarning
}

extension Notification.Name {
    /// 内存收缩广播。订阅方只释放内存中的缓存，**不得删除任何落盘数据**。
    public static let iceMemoryTrim = Notification.Name("com.wangzicheng.icemovie.memoryTrim")
}

/// 内存收缩广播的发送与解析。
///
/// `AppDelegate` 在生命周期回调里 `post`，各缓存模块用 `NotificationCenter` 订阅；
/// 与既有 `didReceiveMemoryWarningNotification` 的处理方式保持一致，不引入新的注册表。
public enum MemoryTrim {
    public static let reasonKey = "reason"

    public static func post(reason: MemoryTrimReason) {
        NotificationCenter.default.post(
            name: .iceMemoryTrim,
            object: nil,
            userInfo: [reasonKey: reason.rawValue]
        )
    }

    public static func reason(from notification: Notification) -> MemoryTrimReason? {
        guard let raw = notification.userInfo?[reasonKey] as? String else { return nil }
        return MemoryTrimReason(rawValue: raw)
    }
}
