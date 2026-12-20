import BackgroundTasks
import Foundation
import IceCore
import UIKit

/// 充电/空闲时继续当前目录的缩略图预热。
@MainActor
enum ThumbnailPrewarmBackground {
    nonisolated static let identifier = "com.wangzicheng.icemovie.thumbnail-prewarm"
    /// 后台预热的内存水位上限。超过就立刻收尾，不再继续解码缩略图。
    ///
    /// 后台进程被 jetsam 时不会有内存警告，采样到的水位是唯一能提前收手的信号；
    /// 1.2GB 远高于前台实测峰值（~250MB），正常预热不会触发。
    nonisolated static let memoryCeilingMB: Double = 1200

    nonisolated(unsafe) private static weak var store: LibraryStore?

    static func attach(_ store: LibraryStore) {
        self.store = store
    }

    static func detach(_ store: LibraryStore) {
        guard self.store === store else { return }
        self.store = nil
    }

    nonisolated static func register() {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: identifier,
            using: nil
        ) { @Sendable task in
            // BGTaskScheduler 在后台队列回调；这里不能继承 @MainActor，
            // 否则 Swift 6 会在回调入口直接触发 dispatch_assert_queue 崩溃。
            // BGTask 由系统保证可跨队列传递，装箱后显式送进主线程。
            let box = TaskBox(task: task)
            Task { @MainActor in
                let task = box.task
                guard let processing = task as? BGProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                await handle(processing)
            }
        }
    }

    static func schedule() {
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresExternalPower = true
        request.requiresNetworkConnectivity = true
        request.earliestBeginDate = Date().addingTimeInterval(60)
        do {
            try BGTaskScheduler.shared.submit(request)
            Log.debug(.thumbnail, "已登记缩略图后台预热任务")
        } catch {
            Log.debug(
                .thumbnail,
                "缩略图后台预热任务登记失败：\(error.localizedDescription)"
            )
        }
    }

    private static func handle(_ task: BGProcessingTask) async {
        let expired = ExpirationFlag()
        let session: BackgroundPrewarmSession
        let controller: ThumbnailPrewarmController
        do {
            guard let initialStore = Self.store,
                  let activeController = initialStore.prewarmController,
                  activeController.isActive else {
                task.expirationHandler = nil
                task.setTaskCompleted(success: true)
                return
            }
            controller = activeController
            session = BackgroundPrewarmSession(store: initialStore, expired: expired)
            task.expirationHandler = { @Sendable in
                // 过期回调只操作本次任务绑定的 store 引用，不读取全局静态 store，
                // 晚到回调绝不会暂停已经新建的会话。
                expired.mark()
                Task { @MainActor in
                    session.expire()
                }
            }
            initialStore.resumeThumbnailPrewarm()
        }
        // do 块结束后局部 initialStore 强引用已释放，睡眠期间只由 session 弱持有 store；
        // 断开连接后旧 store 可以立即释放，不再被后台任务钉住。
        Log.info(
            .thumbnail,
            "后台预热开始 进度=\(controller.completed)/\(controller.total) "
                + "内存=\(String(format: "%.0f", MemoryFootprint.currentMB))MB"
        )
        var ticks = 0
        var hitCeiling = false
        while !expired.isMarked, !Task.isCancelled {
            // 每一轮重新弱取 store，避免跨 sleep 强持有已断开的旧会话。
            var shouldStop = false
            var active = false
            if let store = session.store {
                if let current = store.prewarmController, current.isActive {
                    active = true
                    if MemoryFootprint.currentMB >= Self.memoryCeilingMB {
                        hitCeiling = true
                        shouldStop = true
                        Log.notice(
                            .thumbnail,
                            "后台预热达到内存上限，提前收尾 "
                                + "内存=\(String(format: "%.0f", MemoryFootprint.currentMB))MB "
                                + "上限=\(Int(Self.memoryCeilingMB))MB"
                        )
                    }
                } else {
                    shouldStop = true
                }
            } else {
                shouldStop = true
            }
            if shouldStop || !active { break }
            try? await Task.sleep(for: .seconds(1))
            ticks += 1
            if expired.isMarked || Task.isCancelled { break }
            if ticks % 10 == 0, let store = session.store,
               let current = store.prewarmController {
                Log.info(
                    .thumbnail,
                    "后台预热采样 进度=\(current.completed)/\(current.total) "
                        + "内存=\(String(format: "%.0f", MemoryFootprint.currentMB))MB "
                        + "峰值=\(String(format: "%.0f", MemoryFootprint.peakMB))MB"
                )
            }
        }

        // 清理过期回调，避免任务完成后再触发旧闭包；结束前在时限内刷出侧车。
        task.expirationHandler = nil
        let expiring = expired.isMarked
        if let store = session.store {
            if expiring {
                store.cancelThumbnailPrewarm()
            } else if store.prewarmController?.isActive == true {
                store.pauseThumbnailPrewarm()
            }
            await store.flushThumbnailPrewarmBounded(timeout: 2.0)
            controllerInactiveLog(store: store, expired: expiring, hitCeiling: hitCeiling)
        }
        session.complete()
        task.setTaskCompleted(success: !expiring)
        if !expiring, !hitCeiling {
            // 仍然活跃且在内存上限内，继续排下一次。
            if let store = session.store, store.prewarmController?.isActive == true {
                schedule()
            }
        }
    }

    private static func controllerInactiveLog(
        store: LibraryStore,
        expired: Bool,
        hitCeiling: Bool
    ) {
        let controller = store.prewarmController
        Log.info(
            .thumbnail,
            "后台预热结束 进度=\(controller?.completed ?? 0)/\(controller?.total ?? 0) "
                + "内存=\(String(format: "%.0f", MemoryFootprint.currentMB))MB "
                + "峰值=\(String(format: "%.0f", MemoryFootprint.peakMB))MB "
                + "过期=\(expired) 触顶=\(hitCeiling)"
        )
    }
}

/// 一次 BGTask 的会话状态：只弱持有启动时对应的 LibraryStore，
/// 过期回调与晚到回调都不能访问全局静态 store。
@MainActor
private final class BackgroundPrewarmSession {
    weak var store: LibraryStore?
    private let expired: ExpirationFlag
    private var completed = false

    init(store: LibraryStore, expired: ExpirationFlag) {
        self.store = store
        self.expired = expired
    }

    func expire() {
        guard !completed else { return }
        expired.mark()
        store?.cancelThumbnailPrewarm()
    }

    func complete() {
        completed = true
    }
}

/// BGTask 由系统在后台队列创建并回调，跨 actor 传递前显式装箱。
private struct TaskBox: @unchecked Sendable {
    let task: BGTask
}

/// BGTask 过期回调在后台线程触发，用一个带锁标志避免跨 actor 直接读写局部变量。
private final class ExpirationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var marked = false

    var isMarked: Bool {
        lock.lock()
        defer { lock.unlock() }
        return marked
    }

    func mark() {
        lock.lock()
        marked = true
        lock.unlock()
    }
}
