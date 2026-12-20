import Foundation

/// 会话健康状态。供诊断页与上层提示使用。
public enum SMBSessionState: Sendable, Equatable {
    case idle
    case connected
    case reconnecting(attempt: Int)
    case failed(String)

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

/// 指数退避策略。纯逻辑，便于单测；SMBClient 只负责执行。
public struct SMBReconnectPolicy: Sendable, Equatable {
    public let delays: [TimeInterval]

    public init(delays: [TimeInterval] = [1, 2, 4, 8, 16, 30]) {
        self.delays = delays
    }

    public var maxAttempts: Int { delays.count }

    /// attempt 从 1 开始；超出次数返回 nil，表示停止重试。
    public func delay(forAttempt attempt: Int) -> TimeInterval? {
        guard attempt >= 1, attempt <= delays.count else { return nil }
        return delays[attempt - 1]
    }
}

/// SMBClient 重连状态机的纯逻辑判定，供实现与单元测试共用，
/// 保证「单飞重连、epoch 过期结果丢弃、失败态不误判为可用」三件事可回归。
enum SMBReconnectPolicyEvaluator: Sendable {
    /// 已有健康会话或已有在途重连时不再启动第二条重连。
    static func shouldStartReconnect(
        expectedEpoch: Int,
        currentEpoch: Int,
        hasActiveReconnect: Bool,
        hasHealthySession: Bool
    ) -> Bool {
        expectedEpoch == currentEpoch && !hasActiveReconnect && !hasHealthySession
    }

    /// 重连结果只有在会话 epoch 未变且当前没有健康会话时才允许安装。
    static func shouldInstallReconnectedManager(
        isCurrentSession: Bool,
        hasHealthySession: Bool
    ) -> Bool {
        isCurrentSession && !hasHealthySession
    }

    /// 失败状态即使还拿着旧 manager 引用也不能视为可用。
    static func isSessionUsable(
        state: SMBSessionState,
        hasManager: Bool,
        clientConnected: Bool
    ) -> Bool {
        guard case .connected = state else { return false }
        return hasManager && clientConnected
    }
}
