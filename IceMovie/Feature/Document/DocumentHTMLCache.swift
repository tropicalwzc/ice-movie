import Foundation
import IceCore
import MediaLibraryKit

/// 会话内 Markdown HTML 缓存。
///
/// key 包含数据源命名空间、路径、大小与修改时间；共享切换或源文件变化后
/// 自然失效。缓存只存已生成的 HTML，不存 WKWebView。
@MainActor
final class DocumentHTMLCache {
    static let shared = DocumentHTMLCache()

    private let cache = NSCache<NSString, NSString>()

    private init() {
        cache.totalCostLimit = 16 * 1024 * 1024
        // 单例进程内常驻：NSCache 自带的内存压力淘汰在后台并不可靠，
        // 退后台/内存警告时必须主动清一次。
        NotificationCenter.default.addObserver(
            forName: .iceMemoryTrim,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // queue 指定 .main，AppDelegate 的广播也来自主线程，这里必然在主 actor 上。
            MainActor.assumeIsolated {
                self?.purge()
            }
        }
    }

    func html(for entry: MediaEntry, namespace: String) -> String? {
        cache.object(forKey: key(for: entry, namespace: namespace) as NSString) as String?
    }

    func store(_ html: String, for entry: MediaEntry, namespace: String) {
        cache.setObject(
            html as NSString,
            forKey: key(for: entry, namespace: namespace) as NSString,
            cost: html.utf8.count
        )
    }

    /// 只释放内存中的 HTML；重新打开文档时会重新渲染。
    func purge() {
        cache.removeAllObjects()
        Log.debug(.app, "文档 HTML 内存缓存已清空")
    }

    private func key(for entry: MediaEntry, namespace: String) -> String {
        let modified = entry.modified?.timeIntervalSince1970 ?? 0
        return "\(namespace)|\(entry.path)|\(entry.size)|\(modified)"
    }
}
