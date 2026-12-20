import Foundation
import IceCore
import RenderKit
import SwiftUI
import UIKit

/// 进程存活心跳：把「上次进程还活着的时间」持续落盘。
///
/// 用途：排查「播放中退后台，很久之后回来发现 App 重新启动」时，区分三种情况——
/// - 真崩溃：设备系统日志里会出现 .ips（`devicectl` 可直接拉取定位）；
/// - 挂起后被系统回收（最常见却最像闪退）：**不产生任何崩溃日志**，只有
///   「最后心跳 ↔ 下次冷启动」的时间差能证明进程是在后台被收走的，
///   而不是回前台那一刻才挂；
/// - 正常前后台切换：心跳持续，下次回前台不会出现冷启动。
enum LifecycleHeartbeat {
    private static let lastAliveKey = "lifecycle.lastAliveAt"
    private static let lastEventKey = "lifecycle.lastEvent"
    private static let launchRecordFileName = "ice-heartbeat-launch.json"

    private struct LaunchSnapshot {
        let lastAliveAt: Date?
        let gap: TimeInterval?
        let capturedAt: Date
        let sessionID: String
    }

    private static let lock = NSLock()
    private static let sessionID = UUID().uuidString
    nonisolated(unsafe) private static var launchSnapshot: LaunchSnapshot?
    nonisolated(unsafe) private static var aliveLoopStarted = false
    private static let bootTime = Date().addingTimeInterval(-ProcessInfo.processInfo.systemUptime)

    /// 当前 App 是否处于后台；供播放器初始化/前台恢复判断，避免在主线程同步读 UIKit。
    static var isAppInBackground: Bool {
        PlaybackAppState.isInBackground
    }

    /// 冷启动初始状态（AppDelegate 在主线程设置）。
    static func setInitialAppBackgroundState(_ background: Bool) {
        PlaybackAppState.isInBackground = background
    }

    /// 冷启动间隔纯函数，便于测试数小时后冷启动的真实差值。
    static func launchGap(previous: Date?, now: Date) -> TimeInterval? {
        previous.map { now.timeIntervalSince($0) }
    }
    /// 仅测试用：重置内存快照与持久化心跳，隔离测试顺序。
    static func resetStateForTesting(clearStorage: Bool) {
        lock.lock()
        launchSnapshot = nil
        aliveLoopStarted = false
        lock.unlock()
        if clearStorage {
            let defaults = UserDefaults.standard
            defaults.removeObject(forKey: lastAliveKey)
            defaults.removeObject(forKey: lastEventKey)
            let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent(launchRecordFileName)
            try? FileManager.default.removeItem(at: url)
        }
    }


    /// 冷启动时调用：先保存上次心跳与真实间隔，再重置心跳并落盘启动记录。
    /// 间隔超过 1 分钟即说明进程曾被系统回收（或被脚本重装后首启）。
    static func noteLaunchAndLog() {
        let now = Date()
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: lastAliveKey) as? Date
        let gap = launchGap(previous: previous, now: now)
        let snapshot = LaunchSnapshot(
            lastAliveAt: previous,
            gap: gap,
            capturedAt: now,
            sessionID: sessionID
        )
        lock.lock()
        if launchSnapshot == nil {
            launchSnapshot = snapshot
        }
        lock.unlock()

        // 先写独立启动记录，不依赖稍后才启用的调试文件日志。
        persistLaunchRecord(snapshot)
        markAlive(now)

        let lastEvent = lastSceneEventDescription(defaults: defaults)
        if let previous, let gap {
            if gap > 60 {
                Log.notice(
                    .app,
                    "冷启动：上次存活 \(stamp(previous))，距今 "
                        + "\(formattedGap(gap))；期间进程曾被系统回收或手动结束（回前台时看到的重启并非当时崩溃） "
                        + "会话=\(sessionID.prefix(8)) 上次场景=\(lastEvent)"
                )
            } else {
                Log.info(
                    .app,
                    "冷启动：上次存活 \(stamp(previous))，间隔 \(Int(gap))s "
                        + "会话=\(sessionID.prefix(8)) 上次场景=\(lastEvent)"
                )
            }
        } else {
            Log.info(
                .app,
                "冷启动：没有历史心跳记录（首次安装或重装） 会话=\(sessionID.prefix(8))"
            )
        }
    }

    /// 供启动快照（ice-launch.json）附带：上次存活时间与距本次启动的间隔。
    /// 必须始终读取冷启动时保存的快照，不能读取已被重置的 lastAliveAt。
    static func lastAliveSummary() -> [String: String] {
        lock.lock()
        let snapshot = launchSnapshot
        lock.unlock()
        var result: [String: String] = [
            "sessionID": sessionID,
            "bootTime": stamp(bootTime),
            "bootUptimeSeconds": String(format: "%.0f", ProcessInfo.processInfo.systemUptime),
        ]
        if let snapshot {
            result["capturedAt"] = stamp(snapshot.capturedAt)
            result["lastAliveGapSeconds"] = snapshot.gap.map { String(format: "%.0f", $0) } ?? ""
            if let previous = snapshot.lastAliveAt {
                result["lastAliveAt"] = stamp(previous)
            }
        }
        result["lastSceneEvent"] = lastSceneEventDescription(defaults: .standard)
        return result
    }

    /// 前后台切换时调用：立即落盘一次并记录场景事件（与 30 秒存活心跳分开，
    /// 存活循环不会覆盖关键回前台记录）。
    static func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .background:
            recordSceneTransition(background: true, label: "background")
        case .active:
            recordSceneTransition(background: false, label: "active")
        case .inactive:
            recordInactiveEvent()
        @unknown default:
            markAliveNow()
        }
    }

    /// `.inactive`（控制中心、来电浮层等）只落盘事件，不误判为后台。
    private static func recordInactiveEvent() {
        let now = Date()
        persistSceneEvent(label: "inactive", at: now)
        markAlive(now)
        Log.info(.app, "生命周期：进入非活跃 会话=\(sessionID.prefix(8))")
    }

    private static func persistSceneEvent(label: String, at date: Date) {
        let event: [String: String] = [
            "phase": label,
            "at": stamp(date),
            "sessionID": sessionID,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: event),
           let text = String(data: data, encoding: .utf8) {
            UserDefaults.standard.set(text, forKey: lastEventKey)
        }
    }

    static func recordSceneTransition(background: Bool, label: String) {
        let now = Date()
        PlaybackAppState.isInBackground = background
        persistSceneEvent(label: label, at: now)
        markAlive(now)
        if background {
            Log.notice(.app, "生命周期：进入后台 会话=\(sessionID.prefix(8))")
        } else {
            Log.notice(.app, "生命周期：回到前台 会话=\(sessionID.prefix(8))")
        }
    }

    /// 仅用于兼容旧调用：落盘当前存活时间，不修改场景事件。
    static func markAliveNow() {
        markAlive(Date())
    }

    /// 进程存活期间持续补记；不覆盖关键场景切换事件。
    static func startAliveLoop() {
        lock.lock()
        if aliveLoopStarted {
            lock.unlock()
            return
        }
        aliveLoopStarted = true
        lock.unlock()
        Task.detached(priority: .utility) {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled else { return }
                markAliveNow()
            }
        }
    }

    private static var lastAliveAt: Date? {
        UserDefaults.standard.object(forKey: lastAliveKey) as? Date
    }

    private static func markAlive(_ date: Date) {
        UserDefaults.standard.set(date, forKey: lastAliveKey)
    }

    private static func lastSceneEventDescription(defaults: UserDefaults) -> String {
        defaults.string(forKey: lastEventKey) ?? "无"
    }

    private static func persistLaunchRecord(_ snapshot: LaunchSnapshot) {
        var record: [String: String] = [
            "sessionID": snapshot.sessionID,
            "capturedAt": stamp(snapshot.capturedAt),
            "bootTime": stamp(bootTime),
            "bootUptimeSeconds": String(format: "%.0f", ProcessInfo.processInfo.systemUptime),
            "lastSceneEvent": lastSceneEventDescription(defaults: .standard),
        ]
        if let previous = snapshot.lastAliveAt {
            record["lastAliveAt"] = stamp(previous)
        }
        if let gap = snapshot.gap {
            record["lastAliveGapSeconds"] = String(format: "%.0f", gap)
        }
        guard let data = try? JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted]) else {
            return
        }
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(launchRecordFileName)
        try? data.write(to: url, options: [.atomic])
    }

    private static func formattedGap(_ seconds: TimeInterval) -> String {
        if seconds >= 3600 {
            return String(format: "%.1f 小时", seconds / 3600)
        }
        return String(format: "%.1f 分钟", seconds / 60)
    }

    private static func stamp(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }
}
