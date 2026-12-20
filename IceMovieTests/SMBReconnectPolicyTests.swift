import Darwin
@testable import IceMovie
@testable import SMBSession
import XCTest

final class SMBReconnectPolicyTests: XCTestCase {
    func testDefaultBackoffSequence() {
        let policy = SMBReconnectPolicy()
        XCTAssertEqual(policy.maxAttempts, 6)
        XCTAssertEqual(
            (1...6).map { policy.delay(forAttempt: $0) },
            [1, 2, 4, 8, 16, 30]
        )
        XCTAssertNil(policy.delay(forAttempt: 0))
        XCTAssertNil(policy.delay(forAttempt: 7))
    }

    func testCustomBackoffSequence() {
        let policy = SMBReconnectPolicy(delays: [0.1, 0.2])
        XCTAssertEqual(policy.maxAttempts, 2)
        XCTAssertEqual(policy.delay(forAttempt: 1), 0.1)
        XCTAssertEqual(policy.delay(forAttempt: 2), 0.2)
        XCTAssertNil(policy.delay(forAttempt: 3))
    }

    func testRecoverableErrorClassification() {
        XCTAssertFalse(SMBConnectionError.authenticationFailed("bad").isRecoverable)
        XCTAssertFalse(SMBConnectionError.invalidAddress("bad").isRecoverable)
        XCTAssertFalse(SMBConnectionError.nameNotResolved("bad").isRecoverable)
        XCTAssertTrue(SMBConnectionError.unreachable("down").isRecoverable)
        XCTAssertTrue(SMBConnectionError.staleHandle("closed").isRecoverable)
        XCTAssertTrue(SMBConnectionError.notConnected.isRecoverable)
        XCTAssertTrue(SMBConnectionError.failed("x").isRecoverable)
    }

    func testSingleFlightAndEpochDecisions() {
        XCTAssertTrue(
            SMBReconnectPolicyEvaluator.shouldStartReconnect(
                expectedEpoch: 3,
                currentEpoch: 3,
                hasActiveReconnect: false,
                hasHealthySession: false
            )
        )
        XCTAssertFalse(
            SMBReconnectPolicyEvaluator.shouldStartReconnect(
                expectedEpoch: 3,
                currentEpoch: 3,
                hasActiveReconnect: true,
                hasHealthySession: false
            ),
            "已有在途重连时不得启动第二个 manager"
        )
        XCTAssertFalse(
            SMBReconnectPolicyEvaluator.shouldStartReconnect(
                expectedEpoch: 2,
                currentEpoch: 3,
                hasActiveReconnect: false,
                hasHealthySession: false
            ),
            "旧 epoch 的请求不得再发起重连"
        )
        XCTAssertTrue(
            SMBReconnectPolicyEvaluator.shouldInstallReconnectedManager(
                isCurrentSession: true,
                hasHealthySession: false
            )
        )
        XCTAssertFalse(
            SMBReconnectPolicyEvaluator.shouldInstallReconnectedManager(
                isCurrentSession: true,
                hasHealthySession: true
            ),
            "已有健康会话时旧重连结果必须丢弃"
        )
        XCTAssertFalse(
            SMBReconnectPolicyEvaluator.shouldInstallReconnectedManager(
                isCurrentSession: false,
                hasHealthySession: false
            )
        )
    }

    func testFailedStateNotUsableEvenWithManagerReference() {
        XCTAssertFalse(
            SMBReconnectPolicyEvaluator.isSessionUsable(
                state: .failed("down"),
                hasManager: true,
                clientConnected: true
            )
        )
        XCTAssertFalse(
            SMBReconnectPolicyEvaluator.isSessionUsable(
                state: .reconnecting(attempt: 1),
                hasManager: true,
                clientConnected: true
            )
        )
        XCTAssertTrue(
            SMBReconnectPolicyEvaluator.isSessionUsable(
                state: .connected,
                hasManager: true,
                clientConnected: true
            )
        )
        XCTAssertFalse(
            SMBReconnectPolicyEvaluator.isSessionUsable(
                state: .connected,
                hasManager: true,
                clientConnected: false
            )
        )
    }

    func testIgnoredSigpipeTurnsClosedSocketWriteIntoEPIPE() {
        AppDelegate.installSignalSafety()
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer {
            close(fds[0])
            close(fds[1])
        }
        close(fds[1])
        fds[1] = -1
        let payload: [UInt8] = [1, 2, 3, 4]
        let result = payload.withUnsafeBytes { buffer in
            write(fds[0], buffer.baseAddress, buffer.count)
        }
        XCTAssertEqual(result, -1, "关闭对端后写 socket 应返回错误而不是使进程被 SIGPIPE 终止")
        XCTAssertEqual(errno, EPIPE)
    }

    func testSMB2ClientContextSnapshotAndGeneration() throws {
        let client = try SMB2Client(timeout: 0.1)
        XCTAssertEqual(client.fileDescriptor, -1)
        XCTAssertEqual(client.handleGeneration, 0)
        try client.withThreadSafeContext { _ in
            client.invalidateFileHandlesLocked()
        }
        XCTAssertEqual(client.handleGeneration, 1)
        XCTAssertEqual(client.fileDescriptor, -1)
    }
}
