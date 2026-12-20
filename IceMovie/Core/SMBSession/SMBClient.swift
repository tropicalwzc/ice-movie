import Foundation
import IceCore
import Network

public struct SMBShare: Sendable, Identifiable, Hashable {
    public let name: String
    public let comment: String

    public var id: String { name }

    public init(name: String, comment: String) {
        self.name = name
        self.comment = comment
    }
}

/// 目录条目。媒体库只关心这几项，因此收敛为强类型，避免上层接触 URLResourceKey 字典。
public struct SMBEntry: Sendable, Identifiable, Hashable {
    public let name: String
    public let isDirectory: Bool
    public let size: Int64
    public let modified: Date?

    public var id: String { name }

    public init(name: String, isDirectory: Bool, size: Int64, modified: Date?) {
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.modified = modified
    }
}

/// 连接类错误。刻意区分「名称解析失败」与「主机不可达」，
/// 因为局域网里这两者的处置方式完全不同（换名称 vs 查网络）。
public enum SMBConnectionError: LocalizedError, Sendable {
    case invalidAddress(String)
    case nameNotResolved(String)
    case unreachable(String)
    case authenticationFailed(String)
    case staleHandle(String)
    case notConnected
    case fileNotFound(String)
    case alreadyExists(String)
    case failed(String)

    /// 认证与地址类错误重试没有意义；网络与句柄类错误可以尝试重连后重试一次。
    public var isRecoverable: Bool {
        switch self {
        case .authenticationFailed, .invalidAddress, .nameNotResolved, .fileNotFound, .alreadyExists:
            false
        case .unreachable, .staleHandle, .notConnected, .failed:
            true
        }
    }

    public var errorDescription: String? {
        switch self {
        case .invalidAddress(let value):
            "地址格式无效：\(value)"
        case .nameNotResolved(let value):
            "无法解析主机名「\(value)」，可尝试改用 IP 地址或补全 .local 后缀"
        case .unreachable(let detail):
            "主机不可达，请检查网络与主机电源：\(detail)"
        case .authenticationFailed(let detail):
            "认证失败，请检查用户名与密码：\(detail)"
        case .staleHandle(let detail):
            "文件句柄已失效，会话可能已断开：\(detail)"
        case .notConnected:
            "尚未连接共享"
        case .fileNotFound(let detail):
            "文件不存在或已被移动：\(detail)"
        case .alreadyExists(let path):
            "目标文件已存在，未覆盖：\(path)"
        case .failed(let detail):
            "连接失败：\(detail)"
        }
    }
}

/// SMB 会话。持有单条连接，负责心跳、退避重连与读写重试。
public actor SMBClient {
    private struct ConnectKey: Equatable, Sendable {
        let host: String
        let port: Int?
        let user: String
        let password: String
        let share: String
    }

    private struct SessionCredentials: Equatable, Sendable {
        let address: SMBHostAddress
        let user: String
        let password: String
        let share: String
    }

    private var manager: SMB2Manager?
    /// manager 安装/失效次数；用于丢弃跨等待的旧会话操作。
    private var managerEpoch: UInt64 = 0
    private var connectedShare: String?
    private var connectedHost: String?
    private var session: SessionCredentials?
    private var heartbeatTask: Task<Void, Never>?
    /// 单一在途重连任务：心跳、请求级重试和共享切换共用。
    private var reconnectTask: Task<Void, Error>?
    private var reconnectToken: UUID?
    private var lastReconnectError: SMBConnectionError?
    private var connectTask: Task<Void, Error>?
    private var connectTaskKey: ConnectKey?
    private var connectGeneration = 0
    private var state: SMBSessionState = .idle
    private var readScheduler = SMBReadScheduler(label: "smb-read")
    private var readLimitBytesPerSecond = 0
    private let blockingQueue = DispatchQueue(label: "com.wangzicheng.icemovie.smb-blocking", qos: .utility)
    /// 必须低于播放调度器的 30 秒期限，让不可取消的同步 pread 能有界退出。
    private static let operationTimeout: TimeInterval = 25
    /// 首次连接与自动重连共用同一套解析重试；覆盖路由器 DNS 刚重启/Wi-Fi 漫游窗口。
    private static let resolutionRetryDelays: [Duration] = [
        .zero,
        .milliseconds(300),
        .milliseconds(800),
        .seconds(1.8),
    ]
    /// 进程内最近成功地址只作 DNS 故障时的重连回退，不作为持久化身份。
    private static let resolutionFallbackAge: TimeInterval = 30 * 60
    private var resolvedAddressCache = SMBResolvedAddressCache()

    private struct ResolvedEndpoint {
        let url: URL
        let usedFallback: Bool
    }

    enum ErrorContext {
        case connection
        case fileOperation
    }

    private let heartbeatInterval: Duration
    private let reconnectPolicy: SMBReconnectPolicy

    public init(
        heartbeatInterval: Duration = .seconds(20),
        reconnectPolicy: SMBReconnectPolicy = SMBReconnectPolicy(),
        readLimitKBps: Int = 0
    ) {
        self.heartbeatInterval = heartbeatInterval
        self.reconnectPolicy = reconnectPolicy
        readLimitBytesPerSecond = max(0, readLimitKBps) * 1024
        readScheduler.setLimit(bytesPerSecond: readLimitBytesPerSecond)
    }

    deinit {
        // 显式关闭让 worker 线程与心跳/重连任务在有界时间内退出。
        heartbeatTask?.cancel()
        reconnectTask?.cancel()
        connectTask?.cancel()
        readScheduler.shutdown()
    }

    public func currentState() -> SMBSessionState { state }

    /// 当前是否拥有可用的活跃会话（不是仅凭非空的旧 manager 引用判断）。
    public func isSessionReady() -> Bool {
        managerIsUsable
    }

    private var managerIsUsable: Bool {
        guard let manager else { return false }
        let connected = manager.client?.isConnected ?? false
        return SMBReconnectPolicyEvaluator.isSessionUsable(
            state: state,
            hasManager: true,
            clientConnected: connected
        )
    }

    private func currentManagerIfUsable() -> SMB2Manager? {
        managerIsUsable ? manager : nil
    }

    private func currentManagerOrThrow() throws -> SMB2Manager {
        guard let manager = currentManagerIfUsable() else {
            throw lastReconnectError ?? SMBConnectionError.notConnected
        }
        return manager
    }

    /// 仅用于带宽验收：动态调整总读取速率。
    public func setReadLimit(kbps: Int) {
        readLimitBytesPerSecond = max(0, kbps) * 1024
        readScheduler.setLimit(bytesPerSecond: readLimitBytesPerSecond)
    }

    /// 是否仍保留可重连的会话凭据。
    public func hasStoredSession() -> Bool {
        session != nil
    }

    // MARK: - 会话

    /// 建立到指定共享的会话。地址可以是 IP、DNS 名、`.local` 名称或带 `smb://` 前缀的完整 URL。
    public func connect(host: String, user: String, password: String, share: String) async throws {
        let (address, url) = try await prepareEndpoint(input: host)
        let targetShare = share.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            .isEmpty ? (address.share ?? share) : share
        let key = ConnectKey(
            host: address.host,
            port: address.port,
            user: user,
            password: password,
            share: targetShare
        )

        // actor 在 prepareEndpoint 等 await 点会重入。启动页和播放页可能同时请求
        // 同一个共享，必须复用同一条建连任务，不能第二次 connect 把第一条会话断掉。
        if connectTaskKey == key, let connectTask {
            return try await connectTask.value
        }
        connectTask?.cancel()
        connectGeneration &+= 1
        let generation = connectGeneration
        let task = Task { [weak self] in
            guard let self else { throw CancellationError() }
            try await self.performConnect(
                address: address,
                url: url,
                targetShare: targetShare,
                user: user,
                password: password,
                generation: generation
            )
        }
        connectTask = task
        connectTaskKey = key
        defer {
            if connectGeneration == generation {
                connectTask = nil
                connectTaskKey = nil
            }
        }
        try await task.value
    }

    private func performConnect(
        address: SMBHostAddress,
        url: URL,
        targetShare: String,
        user: String,
        password: String,
        generation: Int
    ) async throws {
        try Task.checkCancellation()
        guard connectGeneration == generation else { throw CancellationError() }
        Log.info(.smb, "开始连接 host=\(address.raw) share=\(targetShare) user=\(user)")
        let began = Date()
        await teardownCurrentSession()
        try Task.checkCancellation()
        guard connectGeneration == generation else { throw CancellationError() }

        let credential = URLCredential(user: user, password: password, persistence: .forSession)
        guard let manager = SMB2Manager(url: url, credential: credential) else {
            Log.error(.smb, "无法构造会话 host=\(address.raw)")
            throw SMBConnectionError.invalidAddress(address.raw)
        }
        manager.timeout = Self.operationTimeout
        do {
            try await manager.connectShare(name: targetShare)
            guard !Task.isCancelled, connectGeneration == generation else {
                try? await manager.disconnectShare(gracefully: false)
                throw CancellationError()
            }
            self.manager = manager
            managerEpoch &+= 1
            self.connectedShare = targetShare
            self.connectedHost = address.raw
            self.session = SessionCredentials(
                address: address,
                user: user,
                password: password,
                share: targetShare
            )
            rememberResolvedAddress(address, url: url)
            lastReconnectError = nil
            state = .connected
            startHeartbeat()
            Log.info(.smb, "共享已连接 share=\(targetShare) 耗时=\(Self.milliseconds(since: began))")
        } catch {
            try? await manager.disconnectShare(gracefully: false)
            if Task.isCancelled || connectGeneration != generation {
                throw CancellationError()
            }
            Self.logRaw(error)
            var mapped = Self.map(error, host: address.raw, context: .connection)
            // libsmb2 在端口未监听时常把底层失败折叠成 EPERM，单看错误码无法与协议问题区分。
            // 只有在归类为「连接失败」时补一次 TCP 探测，避免把主机不可达误报成认证/权限问题。
            if case .failed(let detail) = mapped {
                let probeHost = url.host ?? address.host
                let probePort = UInt16(url.port ?? address.port ?? 445)
                let reachable = await Self.isTCPReachable(
                    host: probeHost,
                    port: probePort
                )
                if !reachable {
                    mapped = .unreachable("TCP \(probeHost):\(probePort) 无响应（\(detail)）")
                }
            }
            state = .failed(mapped.localizedDescription)
            Log.error(.smb, "连接失败 \(mapped.localizedDescription) 耗时=\(Self.milliseconds(since: began))")
            throw mapped
        }
    }

    /// 用当前会话的凭据枚举主机上的共享。已连接共享会包含在结果中。
    public func listShares() async throws -> [SMBShare] {
        guard let session else { throw SMBConnectionError.notConnected }
        return try await listShares(
            host: session.address.raw,
            user: session.user,
            password: session.password
        )
    }

    /// 在同一主机上切换到另一个共享，复用已保存的凭据。
    /// 失败时尝试回到原共享，避免把媒体库留在“已断开”状态。
    public func changeShare(_ share: String) async throws {
        guard let session else { throw SMBConnectionError.notConnected }
        let target = share.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !target.isEmpty, target != session.share else { return }
        do {
            try await connect(
                host: session.address.raw,
                user: session.user,
                password: session.password,
                share: target
            )
        } catch {
            Log.error(.smb, "切换共享失败 target=\(target)，尝试回到 \(session.share)")
            try? await connect(
                host: session.address.raw,
                user: session.user,
                password: session.password,
                share: session.share
            )
            throw error
        }
    }

    public func disconnect() async {
        connectGeneration &+= 1
        connectTask?.cancel()
        connectTask = nil
        connectTaskKey = nil
        // 用户主动断开可能同时切换 Wi-Fi/热点，不能把旧网络地址带入下一次连接。
        resolvedAddressCache.removeAll()
        await teardownCurrentSession()
    }

    private func teardownCurrentSession() async {
        heartbeatTask?.cancel()
        reconnectTask?.cancel()
        heartbeatTask = nil
        reconnectTask = nil
        reconnectToken = nil
        lastReconnectError = nil
        session = nil
        state = .idle
        managerEpoch &+= 1
        readScheduler.cancelAll(error: .disconnected)
        readScheduler.shutdown()
        readScheduler = SMBReadScheduler(label: "smb-read")
        readScheduler.setLimit(bytesPerSecond: readLimitBytesPerSecond)
        guard let manager else { return }
        self.manager = nil
        connectedShare = nil
        connectedHost = nil
        try? await manager.disconnectShare(gracefully: false)
        Log.info(.smb, "会话已断开")
    }

    /// 仅用于诊断：关闭底层连接但保留会话凭据，让心跳走真实的失败→退避→重连路径。
    public func simulateDropForTesting() async {
        guard let manager else { return }
        Log.notice(.smb, "模拟掉线：主动关闭底层连接，等待心跳检测")
        try? await manager.disconnectShare(gracefully: false)
    }

    // MARK: - 心跳与重连

    private func startHeartbeat() {
        heartbeatTask?.cancel()
        let interval = heartbeatInterval
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                // 先睡眠再弱取 self，避免在睡眠期间由 Task 强持有客户端造成释放环。
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                await self.heartbeatTick()
            }
        }
    }

    private func heartbeatTick() async {
        let generation = connectGeneration
        // 不用 managerIsUsable 做前置条件：底层 socket 已断开时 manager 仍在，
        // 必须通过一次 echo 失败进入重连状态机（模拟掉线/长后台半开连接都走这里）。
        guard case .connected = state, let manager else { return }
        do {
            try await manager.echo()
            Log.debug(.smb, "心跳成功 host=\(connectedHost ?? "-")")
        } catch {
            guard generation == connectGeneration, self.manager === manager else { return }
            Log.notice(.smb, "心跳失败，进入自动重连 \(error.localizedDescription)")
            state = .reconnecting(attempt: 0)
            await reconnectWithBackoff()
            // 旧会话的重连结果不能取消新会话刚启动的心跳。
            guard generation == connectGeneration else { return }
            if !state.isConnected {
                // 重连失败：停掉心跳，保留界面状态，等待用户手动重连。
                heartbeatTask?.cancel()
            }
        }
    }

    private func reconnectWithBackoff() async {
        guard let session else { return }
        _ = try? await ensureReconnected(session: session, allowBackoff: true)
    }

    /// 心跳/请求共用单飞重连。actor 在 await 点重入时后来者等待同一任务，
    /// 不会出现两个 manager 互相替换、断开健康连接。
    private func ensureReconnected(
        session: SessionCredentials,
        allowBackoff: Bool
    ) async throws {
        if managerIsUsable { return }
        if let existing = reconnectTask {
            try await existing.value
            if managerIsUsable { return }
            throw lastReconnectError ?? SMBConnectionError.notConnected
        }
        let generation = connectGeneration
        let token = UUID()
        let task = Task { [weak self] in
            guard let self else { throw CancellationError() }
            try await self.runReconnect(
                session: session,
                generation: generation,
                allowBackoff: allowBackoff
            )
        }
        reconnectTask = task
        reconnectToken = token
        defer {
            if reconnectToken == token {
                reconnectTask = nil
                reconnectToken = nil
            }
        }
        do {
            try await task.value
        } catch {
            if managerIsUsable { return }
            throw error
        }
    }

    private func runReconnect(
        session: SessionCredentials,
        generation: Int,
        allowBackoff: Bool
    ) async throws {
        let attempts = allowBackoff ? max(1, reconnectPolicy.maxAttempts) : 1
        var lastError: SMBConnectionError?
        for attempt in 1...attempts {
            if allowBackoff {
                guard let delay = reconnectPolicy.delay(forAttempt: attempt) else { break }
                Log.notice(
                    .smb,
                    "重连退避 attempt=\(attempt)/\(reconnectPolicy.maxAttempts) 间隔=\(delay)s"
                )
                if delay > 0 {
                    try? await Task.sleep(for: .seconds(delay))
                }
            } else if attempt > 1 {
                break
            }
            guard !Task.isCancelled,
                  isCurrentSession(session, generation: generation) else {
                throw CancellationError()
            }
            state = .reconnecting(attempt: allowBackoff ? attempt : 0)

            do {
                let manager = try await makeManager(session: session)
                guard !Task.isCancelled,
                      isCurrentSession(session, generation: generation) else {
                    try? await manager.disconnectShare(gracefully: false)
                    throw CancellationError()
                }
                if managerIsUsable {
                    // 另一个请求已成功安装并验证了健康会话：丢弃本次结果，绝不替换或断开它。
                    try? await manager.disconnectShare(gracefully: false)
                    return
                }
                lastReconnectError = nil
                if installReconnectedManager(manager, session: session, generation: generation) {
                    startHeartbeat()
                    if allowBackoff {
                        Log.info(.smb, "重连成功 attempt=\(attempt) host=\(session.address.raw)")
                    } else {
                        Log.info(.smb, "按请求重连成功 host=\(session.address.raw)")
                    }
                    return
                }
                if managerIsUsable { return }
                throw lastReconnectError ?? SMBConnectionError.staleHandle("重连结果已过期")
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard isCurrentSession(session, generation: generation) else {
                    throw CancellationError()
                }
                let mapped = (error as? SMBConnectionError)
                    ?? Self.map(error, host: session.address.raw, context: .connection)
                lastReconnectError = mapped
                lastError = mapped
                if !mapped.isRecoverable {
                    markConnectionFailed(mapped.localizedDescription)
                    Log.error(.smb, "重连停止：\(mapped.localizedDescription)")
                    throw mapped
                }
                Log.error(
                    .smb,
                    "重连失败 attempt=\(attempt) \(mapped.localizedDescription)"
                )
            }
        }
        guard isCurrentSession(session, generation: generation) else {
            throw CancellationError()
        }
        let message: String
        if allowBackoff {
            message = "连续 \(reconnectPolicy.maxAttempts) 次重连失败"
        } else {
            message = lastError?.localizedDescription ?? "重连失败"
        }
        markConnectionFailed(message)
        Log.error(.smb, "重连停止：\(message)")
        throw lastError ?? SMBConnectionError.notConnected
    }

    /// 明确失败态并清空不可用的 manager 引用；旧 manager 只在后台断开，
    /// 绝不能阻塞 actor 或影响后续新建的会话。
    private func markConnectionFailed(_ message: String) {
        state = .failed(message)
        managerEpoch &+= 1
        connectedShare = nil
        guard let stale = manager else { return }
        manager = nil
        Task.detached(priority: .utility) {
            try? await stale.disconnectShare(gracefully: false)
        }
    }

    /// 请求级修复：只尝试一次，成功后就地恢复，避免目录请求等待完整退避。
    /// 与心跳重连共用单飞状态，避免两个 manager 同时安装。
    private func reconnectNow() async throws {
        if let connectTask {
            try await connectTask.value
            if managerIsUsable { return }
        }
        if let reconnectTask {
            try await reconnectTask.value
            if managerIsUsable { return }
            throw lastReconnectError ?? SMBConnectionError.notConnected
        }
        guard managerIsUsable else {
            guard let session else { throw SMBConnectionError.notConnected }
            try await ensureReconnected(session: session, allowBackoff: false)
            guard managerIsUsable else {
                throw lastReconnectError ?? SMBConnectionError.notConnected
            }
            return
        }
    }

    /// 指定句柄是否仍绑定在当前安装的会话客户端上；重连 / 切换共享后旧句柄失效。
    private func isCurrentHandle(_ handle: SMB2FileHandle) -> Bool {
        guard let client = currentManagerIfUsable()?.client else { return false }
        return handle.isOn(client)
    }

    private func isCurrentSession(_ session: SessionCredentials, generation: Int) -> Bool {
        connectGeneration == generation && self.session == session
    }

    @discardableResult
    private func installReconnectedManager(
        _ newManager: SMB2Manager,
        session: SessionCredentials,
        generation: Int
    ) -> Bool {
        let canInstall = SMBReconnectPolicyEvaluator.shouldInstallReconnectedManager(
            isCurrentSession: isCurrentSession(session, generation: generation),
            hasHealthySession: managerIsUsable
        )
        guard canInstall else {
            Task.detached(priority: .utility) {
                try? await newManager.disconnectShare(gracefully: false)
            }
            return false
        }
        let previous = manager
        manager = newManager
        managerEpoch &+= 1
        connectedHost = session.address.raw
        connectedShare = session.share
        state = .connected
        if let previous, previous !== newManager {
            Task.detached(priority: .utility) {
                try? await previous.disconnectShare(gracefully: false)
            }
        }
        return true
    }

    private func makeManager(session: SessionCredentials) async throws -> SMB2Manager {
        // 心跳/请求级重连也必须先重新解析，并在 DNS 短暂失败时复用最近成功 IPv4。
        let endpoint = try await resolvedEndpoint(
            for: session.address,
            purpose: "重连",
            allowFallback: true
        )
        let credential = URLCredential(
            user: session.user,
            password: session.password,
            persistence: .forSession
        )
        guard let manager = SMB2Manager(url: endpoint.url, credential: credential) else {
            throw SMBConnectionError.invalidAddress(session.address.raw)
        }
        manager.timeout = Self.operationTimeout
        try await manager.connectShare(name: session.share)
        if !endpoint.usedFallback {
            rememberResolvedAddress(session.address, url: endpoint.url)
        }
        return manager
    }

    private func ensureManager() async throws {
        if managerIsUsable { return }
        if let connectTask {
            try await connectTask.value
            if managerIsUsable { return }
        }
        guard session != nil else { throw SMBConnectionError.notConnected }
        try await reconnectNow()
        guard managerIsUsable else {
            throw lastReconnectError ?? SMBConnectionError.notConnected
        }
    }

    private func isCurrent(_ manager: SMB2Manager) -> Bool {
        managerIsUsable && self.manager === manager
    }

    private func requireCurrent(_ manager: SMB2Manager) throws {
        guard isCurrent(manager) else {
            throw SMBConnectionError.staleHandle("会话在操作期间已重连")
        }
    }

    /// 将阻塞型 libsmb2 调用移出 actor/主线程，放到专用串行阻塞队列执行。
    private func runBlocking<T: Sendable>(
        _ body: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            blockingQueue.async {
                continuation.resume(with: Result { try body() })
            }
        }
    }

    private struct OpenedHandle: @unchecked Sendable {
        let box: SMBHandleBox
        let size: Int64?
    }

    private func openReadHandle(
        path: String,
        manager: SMB2Manager,
        client: SMB2Client
    ) async throws -> OpenedHandle {
        let opened = try await runBlocking {
            let handle = try SMB2FileHandle(forReadingAtPath: path, on: client)
            let size = (try? handle.fstat().smb2_size).map(Int64.init)
            return OpenedHandle(box: SMBHandleBox(handle: handle), size: size)
        }
        guard isCurrent(manager) else {
            opened.box.handle.close()
            throw SMBConnectionError.staleHandle("打开文件期间会话已重连")
        }
        return opened
    }

    /// 读取层发现句柄失效时调用：先尝试用当前会话重开，失败则重连一次再开。
    private func reopenHandle(path: String) async throws -> SMBHandleBox {
        if let manager = currentManagerIfUsable(), let client = manager.client {
            do {
                let opened = try await openReadHandle(path: path, manager: manager, client: client)
                Log.info(.smb, "重开文件句柄 \(Log.shortPath(path))")
                return opened.box
            } catch {
                let mapped = (error as? SMBConnectionError)
                    ?? Self.map(error, host: connectedHost ?? "")
                guard mapped.isRecoverable else { throw mapped }
                Log.notice(.smb, "当前会话重开句柄失败，准备重连后重试 \(Log.shortPath(path)) \(mapped.localizedDescription)")
            }
        }

        Log.notice(.smb, "句柄失效且当前会话不可用，重连后重开 \(Log.shortPath(path))")
        try await reconnectNow()
        guard let manager = currentManagerIfUsable(), let client = manager.client else {
            throw lastReconnectError ?? SMBConnectionError.notConnected
        }
        do {
            let opened = try await openReadHandle(path: path, manager: manager, client: client)
            Log.info(.smb, "重连后重开文件句柄 \(Log.shortPath(path))")
            return opened.box
        } catch {
            let mapped = (error as? SMBConnectionError)
                ?? Self.map(error, host: connectedHost ?? "")
            throw mapped
        }
    }

    // MARK: - 枚举

    /// 列出共享内指定目录的条目。共享根目录传空字符串。
    public func listDirectory(path: String = "") async throws -> [SMBEntry] {
        try await ensureManager()
        do {
            return try await fetchDirectory(path: path)
        } catch {
            let mapped = (error as? SMBConnectionError) ?? Self.map(error, host: connectedHost ?? "")
            guard mapped.isRecoverable else { throw mapped }
            Log.notice(.smb, "目录枚举失败，重连后重试一次 path=\(Log.shortPath(path.isEmpty ? "/" : path))")
            try await reconnectNow()
            return try await fetchDirectory(path: path)
        }
    }

    private func fetchDirectory(path: String) async throws -> [SMBEntry] {
        guard let manager = currentManagerIfUsable() else { throw SMBConnectionError.notConnected }
        let began = Date()
        let shown = path.isEmpty ? "/" : path

        do {
            let items = try await manager.contentsOfDirectory(atPath: path)
            try requireCurrent(manager)
            let entries = items.compactMap(Self.makeEntry)
            Log.info(.smb, "目录枚举成功 path=\(shown) 数量=\(entries.count) 耗时=\(Self.milliseconds(since: began))")
            return entries.sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        } catch {
            Self.logRaw(error)
            let mapped = Self.map(error, host: connectedHost ?? "")
            Log.error(.smb, "目录枚举失败 path=\(shown) \(mapped.localizedDescription)")
            throw mapped
        }
    }

    /// 覆盖共享内的文件。
    ///
    /// 先写临时文件并校验大小，再把原文件移到备份、临时文件改名到目标；
    /// 任一步失败都会尽量恢复原文件，避免留下半截照片。
    public func overwriteFile(
        path: String,
        data: Data,
        modified: Date?
    ) async throws {
        try await ensureManager()
        do {
            try await performOverwrite(path: path, data: data, modified: modified)
        } catch {
            let mapped = (error as? SMBConnectionError)
                ?? Self.map(error, host: connectedHost ?? "")
            guard mapped.isRecoverable else { throw mapped }
            Log.notice(.smb, "覆盖写入失败，重连后重试一次 \(Log.shortPath(path))")
            try await reconnectNow()
            do {
                try await performOverwrite(path: path, data: data, modified: modified)
            } catch {
                throw (error as? SMBConnectionError)
                    ?? Self.map(error, host: connectedHost ?? "")
            }
        }
    }

    /// 创建一个新文件，绝不覆盖已有文件。
    ///
    /// 先写同目录临时文件并校验大小，再改名为最终文件；任一步失败都会清理临时文件。
    /// 可恢复错误会重连后重试一次；如果重试时发现最终文件已经完整存在，视为上次
    /// 已成功改名，只是响应丢失。
    /// 读取小型文件（索引/缩略图），带大小上限与重连重试。
    public func readFile(
        path: String,
        maxBytes: Int64,
        priority: SMBReadPriority = .subtitle
    ) async throws -> Data {
        let source: any ByteSource
        do {
            source = try await openByteSource(path: path, priority: priority)
        } catch {
            throw (error as? SMBConnectionError)
                ?? Self.map(error, host: connectedHost ?? "")
        }
        do {
            guard let length = source.length else {
                await source.close()
                throw SMBConnectionError.failed("无法读取文件大小 \(Log.shortPath(path))")
            }
            guard length >= 0, length <= maxBytes else {
                await source.close()
                throw SMBConnectionError.failed(
                    "文件过大 \(Log.shortPath(path)) \(length)/\(maxBytes) 字节"
                )
            }
            var data = Data()
            data.reserveCapacity(Int(length))
            var offset: Int64 = 0
            while offset < length {
                try Task.checkCancellation()
                let chunk = try await source.read(
                    at: offset,
                    count: min(1024 * 1024, Int(length - offset))
                )
                guard !chunk.isEmpty else { break }
                data.append(chunk)
                offset += Int64(chunk.count)
            }
            await source.close()
            guard data.count == Int(length) else {
                throw SMBConnectionError.failed(
                    "读取不完整 \(Log.shortPath(path)) \(data.count)/\(length) 字节"
                )
            }
            return data
        } catch {
            await source.close()
            if Task.isCancelled { throw CancellationError() }
            throw (error as? SMBConnectionError)
                ?? Self.map(error, host: connectedHost ?? "")
        }
    }

    /// 创建目录及其父目录；已存在时直接返回。
    public func createDirectory(path: String) async throws {
        try await ensureManager()
        do {
            try await performCreateDirectory(path: path)
        } catch {
            let mapped = (error as? SMBConnectionError)
                ?? Self.map(error, host: connectedHost ?? "")
            guard mapped.isRecoverable else { throw mapped }
            Log.notice(.smb, "创建目录失败，重连后重试一次 \(Log.shortPath(path))")
            try await reconnectNow()
            try await performCreateDirectory(path: path)
        }
    }

    public func fileExists(path: String) async throws -> Bool {
        try await ensureManager()
        guard let manager = currentManagerIfUsable() else {
            throw SMBConnectionError.notConnected
        }
        let exists = await fileExists(atPath: path, manager: manager)
        try requireCurrent(manager)
        return exists
    }

    private func performCreateDirectory(path: String) async throws {
        guard let manager = currentManagerIfUsable() else {
            throw SMBConnectionError.notConnected
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.isEmpty else { return }
        var current = ""
        for component in components {
            current += current.isEmpty ? String(component) : "/\(component)"
            let exists = await fileExists(atPath: current, manager: manager)
            try requireCurrent(manager)
            if exists { continue }
            do {
                try await manager.createDirectory(atPath: current)
                try requireCurrent(manager)
                Log.debug(.smb, "创建目录成功 \(Log.shortPath(current))")
            } catch {
                let mapped = (error as? SMBConnectionError)
                    ?? Self.map(error, host: connectedHost ?? "")
                if !mapped.isRecoverable { throw mapped }
                // 并发创建或其他客户端已建好时，存在即视为成功。
                let nowExists = await fileExists(atPath: current, manager: manager)
                try requireCurrent(manager)
                if nowExists { continue }
                throw error
            }
        }
    }

    public func createFile(
        path: String,
        data: Data,
        modified: Date?,
        onProgress: (@Sendable (Int64) -> Bool)?
    ) async throws {
        try await ensureManager()
        do {
            try await performCreate(
                path: path,
                data: data,
                modified: modified,
                onProgress: onProgress
            )
        } catch {
            if Task.isCancelled { throw CancellationError() }
            let mapped = (error as? SMBConnectionError)
                ?? Self.map(error, host: connectedHost ?? "")
            guard mapped.isRecoverable else { throw mapped }
            Log.notice(.smb, "创建文件失败，重连后重试一次 \(Log.shortPath(path))")
            try await reconnectNow()
            do {
                try await performCreate(
                    path: path,
                    data: data,
                    modified: modified,
                    onProgress: onProgress
                )
            } catch {
                if Task.isCancelled { throw CancellationError() }
                if let manager = currentManagerIfUsable(),
                   let actual = try? await fileSize(atPath: path, manager: manager),
                   isCurrent(manager),
                   actual == Int64(data.count) {
                    Log.info(
                        .smb,
                        "重试时发现文件已完整存在，视为创建成功 \(Log.shortPath(path)) \(actual)B"
                    )
                    return
                }
                throw (error as? SMBConnectionError)
                    ?? Self.map(error, host: connectedHost ?? "")
            }
        }
    }

    private func performCreate(
        path: String,
        data: Data,
        modified: Date?,
        onProgress: (@Sendable (Int64) -> Bool)?
    ) async throws {
        guard let manager = currentManagerIfUsable() else {
            throw SMBConnectionError.notConnected
        }
        let shareAtStart = connectedShare
        let initiallyExists = await fileExists(atPath: path, manager: manager)
        try requireCurrent(manager)
        guard !initiallyExists else {
            throw SMBConnectionError.alreadyExists(path)
        }

        let tempPath = "\(path).icemovie-tmp-\(UUID().uuidString)"
        let progressState = ProgressAbortState()
        do {
            let progress: @Sendable (Int64) -> Bool = { bytes in
                let shouldContinue = onProgress?(bytes) ?? true
                if !shouldContinue {
                    progressState.markAborted()
                }
                return shouldContinue
            }
            try await manager.write(
                data: data,
                toPath: tempPath,
                progress: progress
            )
            try requireCurrent(manager)
            if progressState.isAborted || Task.isCancelled {
                throw CancellationError()
            }

            let attributes = try await manager.attributesOfItem(atPath: tempPath)
            try requireCurrent(manager)
            let actualSize = (attributes[.fileSizeKey] as? NSNumber)?.int64Value
                ?? (attributes[.fileSizeKey] as? Int64)
                ?? Int64(data.count)
            guard actualSize == Int64(data.count) else {
                throw SMBConnectionError.failed(
                    "写入后大小不一致：\(actualSize)/\(data.count) 字节"
                )
            }

            let finalExists = await fileExists(atPath: path, manager: manager)
            try requireCurrent(manager)
            guard !finalExists else {
                throw SMBConnectionError.alreadyExists(path)
            }
            try await manager.moveItem(atPath: tempPath, toPath: path)
            try requireCurrent(manager)
            if let modified {
                try? await manager.setAttributes(
                    attributes: [.contentModificationDateKey: modified],
                    ofItemAtPath: path
                )
                try requireCurrent(manager)
            }
            Log.info(
                .smb,
                "创建文件成功 \(Log.shortPath(path)) \(data.count)B "
                    + "修改时间=\(modified?.description ?? "保持")"
            )
        } catch {
            await removeTempIfSafe(
                tempPath,
                manager: manager,
                shareAtStart: shareAtStart
            )
            Log.error(
                .smb,
                "创建文件失败 \(Log.shortPath(path)) \(error.localizedDescription) 临时文件已清理"
            )
            if Task.isCancelled { throw CancellationError() }
            if let connection = error as? SMBConnectionError {
                throw connection
            }
            throw error
        }
    }

    /// 删除本次操作临时文件：优先在当前 manager 上做；若会话已重连到同一共享，
    /// 用新 manager 清理；共享已切换则绝不在新共享上触碰路径。
    private func removeTempIfSafe(
        _ tempPath: String,
        manager: SMB2Manager,
        shareAtStart: String?
    ) async {
        if isCurrent(manager) {
            try? await manager.removeItem(atPath: tempPath)
            return
        }
        if let current = currentManagerIfUsable(),
           connectedShare == shareAtStart {
            try? await current.removeItem(atPath: tempPath)
        }
    }

    /// 覆盖写入失败时恢复原文件；仅允许在当前 manager 或重连到同一共享的新
    /// manager 上执行，避免跨共享误写。
    private func restoreBackupIfSafe(
        backupPath: String,
        path: String,
        manager: SMB2Manager,
        shareAtStart: String?
    ) async {
        if isCurrent(manager) {
            try? await manager.moveItem(atPath: backupPath, toPath: path)
            return
        }
        if let current = currentManagerIfUsable(),
           connectedShare == shareAtStart {
            try? await current.moveItem(atPath: backupPath, toPath: path)
        }
    }

    private func fileExists(atPath path: String, manager: SMB2Manager) async -> Bool {
        do {
            _ = try await manager.attributesOfItem(atPath: path)
            return true
        } catch {
            return false
        }
    }

    /// 诊断/清理用：删除共享内的单个文件。只应删除调用方明确创建的文件。
    public func removeFile(path: String) async throws {
        try await ensureManager()
        let manager = try currentManagerOrThrow()
        do {
            try await manager.removeItem(atPath: path)
            if isCurrent(manager) {
                Log.info(.smb, "删除文件成功 \(Log.shortPath(path))")
            }
        } catch {
            guard isCurrent(manager) else {
                throw SMBConnectionError.staleHandle("删除文件期间会话已重连")
            }
            // 删除是幂等操作：共享侧文件可能已被上一轮清理或人工删除。
            // libsmb2 把 STATUS_NO_SUCH_FILE 映射成 POSIX ENOENT（Error code 2），
            // 不能把它当成连接失败，否则侧车清理会持续报错并重试。
            if Self.isMissingFileError(error) {
                Log.debug(.smb, "删除文件时文件已不存在，视为成功 \(Log.shortPath(path))")
                return
            }
            let mapped = (error as? SMBConnectionError)
                ?? Self.map(error, host: connectedHost ?? "")
            Log.error(.smb, "删除文件失败 \(Log.shortPath(path)) \(mapped.localizedDescription)")
            throw mapped
        }
    }

    /// 判断删除失败是否只是目标已不存在。POSIX ENOENT 与 SMB 的
    /// STATUS_NO_SUCH_FILE 都应视为删除成功。
    static func isMissingFileError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain, nsError.code == Int(ENOENT) {
            return true
        }
        let text = nsError.localizedDescription.lowercased()
        return text.contains("error code 2:")
            || text.contains("error code 2 ")
            || text.hasSuffix("error code 2")
            || text.contains("no such file")
            || text.contains("status_no_such_file")
            || text.contains("0xc000000f")
    }

    private func fileSize(atPath path: String, manager: SMB2Manager) async throws -> Int64? {
        let attributes = try await manager.attributesOfItem(atPath: path)
        return (attributes[.fileSizeKey] as? NSNumber)?.int64Value
            ?? (attributes[.fileSizeKey] as? Int64)
    }

    private func performOverwrite(
        path: String,
        data: Data,
        modified: Date?
    ) async throws {
        guard let manager = currentManagerIfUsable() else {
            throw SMBConnectionError.notConnected
        }
        let shareAtStart = connectedShare
        let suffix = UUID().uuidString
        let tempPath = "\(path).icemovie-tmp-\(suffix)"
        let backupPath = "\(path).icemovie-bak-\(suffix)"
        var originalMoved = false

        do {
            try await manager.write(
                data: data,
                toPath: tempPath,
                progress: { _ in true }
            )
            try requireCurrent(manager)

            let attributes = try await manager.attributesOfItem(atPath: tempPath)
            try requireCurrent(manager)
            let actualSize = (attributes[.fileSizeKey] as? NSNumber)?.int64Value
                ?? (attributes[.fileSizeKey] as? Int64)
                ?? Int64(data.count)
            guard actualSize == Int64(data.count) else {
                throw SMBConnectionError.failed(
                    "写入后大小不一致：\(actualSize)/\(data.count) 字节"
                )
            }

            try await manager.moveItem(atPath: path, toPath: backupPath)
            originalMoved = true
            try requireCurrent(manager)

            do {
                try await manager.moveItem(atPath: tempPath, toPath: path)
                try requireCurrent(manager)
            } catch {
                if originalMoved, isCurrent(manager) {
                    try? await manager.moveItem(atPath: backupPath, toPath: path)
                    originalMoved = false
                }
                throw error
            }

            originalMoved = false
            try? await manager.removeItem(atPath: backupPath)
            try requireCurrent(manager)
            if let modified {
                try? await manager.setAttributes(
                    attributes: [.contentModificationDateKey: modified],
                    ofItemAtPath: path
                )
                try requireCurrent(manager)
            }
            Log.info(
                .smb,
                "覆盖写入成功 \(Log.shortPath(path)) \(data.count)B 修改时间=\(modified?.description ?? "保持")"
            )
        } catch {
            await removeTempIfSafe(
                tempPath,
                manager: manager,
                shareAtStart: shareAtStart
            )
            if originalMoved {
                // 恢复失败时保留备份，绝不删除唯一副本；会话已切到其他共享时
                // 不在新共享上执行回滚写入。
                await restoreBackupIfSafe(
                    backupPath: backupPath,
                    path: path,
                    manager: manager,
                    shareAtStart: shareAtStart
                )
            }
            Log.error(.smb, "覆盖写入失败 \(Log.shortPath(path)) \(error.localizedDescription)")
            throw error
        }
    }

    /// 真机验收用：在指定目录创建临时文件、覆盖一次、再删除。
    /// 只操作带 `__icemovie_write_probe_` 前缀的新文件，不触碰用户照片。
    @discardableResult
    public func runWriteProbe(
        directoryPath: String,
        payload: Data
    ) async throws -> Int64 {
        try await ensureManager()
        let manager = try currentManagerOrThrow()
        let shareAtStart = connectedShare
        let prefix = directoryPath.isEmpty ? "" : directoryPath + "/"
        let path = "\(prefix)__icemovie_write_probe_\(UUID().uuidString).png"
        let replacement = Data(repeating: 0x5A, count: max(256, payload.count))
        do {
            try await manager.write(
                data: payload,
                toPath: path,
                progress: { _ in true }
            )
            try requireCurrent(manager)
            let firstAttributes = try await manager.attributesOfItem(atPath: path)
            try requireCurrent(manager)
            let firstSize = (firstAttributes[.fileSizeKey] as? NSNumber)?.int64Value
                ?? Int64(payload.count)
            guard firstSize == Int64(payload.count) else {
                throw SMBConnectionError.failed("探针首次写入大小不一致")
            }

            try await overwriteFile(
                path: path,
                data: replacement,
                modified: Date()
            )
            try await ensureManager()
            let verifiedManager = try currentManagerOrThrow()
            let secondAttributes = try await verifiedManager.attributesOfItem(atPath: path)
            try requireCurrent(verifiedManager)
            let secondSize = (secondAttributes[.fileSizeKey] as? NSNumber)?.int64Value
                ?? Int64(replacement.count)
            guard secondSize == Int64(replacement.count) else {
                throw SMBConnectionError.failed("探针覆盖后大小不一致")
            }

            try await verifiedManager.removeItem(atPath: path)
            Log.info(
                .smb,
                "写入探针成功 \(Log.shortPath(path)) 首次=\(payload.count)B 覆盖=\(replacement.count)B 已删除"
            )
            return Int64(replacement.count)
        } catch {
            if let cleanupManager = currentManagerIfUsable() {
                if isCurrent(manager) || connectedShare == shareAtStart {
                    try? await cleanupManager.removeItem(atPath: path)
                }
            } else if isCurrent(manager) {
                try? await manager.removeItem(atPath: path)
            }
            Log.error(.smb, "写入探针失败 \(error.localizedDescription)")
            throw error
        }
    }

    /// 打开共享内的文件作为随机可读字节源。默认按播放优先级读取。
    public func openByteSource(path: String) async throws -> any ByteSource {
        try await openByteSource(path: path, priority: .playback)
    }

    public func openByteSource(path: String, priority: SMBReadPriority) async throws -> any ByteSource {
        try await ensureManager()
        do {
            return try await openSource(path: path, priority: priority)
        } catch {
            let mapped = (error as? SMBConnectionError) ?? Self.map(error, host: connectedHost ?? "")
            guard mapped.isRecoverable else { throw mapped }
            Log.notice(.smb, "打开文件失败，重连后重试一次 \(Log.shortPath(path))")
            try await reconnectNow()
            return try await openSource(path: path, priority: priority)
        }
    }

    /// 读取启动参数里的整数调优值，缺省用 fallback。
    private func tuningInt(_ flag: String, fallback: Int) -> Int {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: flag),
              arguments.indices.contains(index + 1),
              let value = Int(arguments[index + 1]) else { return fallback }
        return value
    }

    private func openSource(path: String, priority: SMBReadPriority) async throws -> any ByteSource {
        guard let manager = currentManagerIfUsable(), let client = manager.client else {
            throw SMBConnectionError.notConnected
        }
        let opened: OpenedHandle
        do {
            opened = try await openReadHandle(path: path, manager: manager, client: client)
        } catch {
            Self.logRaw(error)
            let mapped = (error as? SMBConnectionError)
                ?? Self.map(error, host: connectedHost ?? "")
            Log.error(.smb, "打开文件失败 \(Log.shortPath(path)) \(mapped.localizedDescription)")
            throw mapped
        }
        let handle = opened.box.handle
        let size = opened.size
        let reopen = SMBHandleProvider(
            open: { [weak self] in
                guard let self else { throw SMBConnectionError.notConnected }
                return try await self.reopenHandle(path: path)
            }
        )
        Log.info(
            .smb,
            "已打开文件 \(Log.shortPath(path)) 大小=\(size ?? -1) 优先级=\(priority.label)"
        )
        // 播放默认 1MB 块 + 约 512MB 预读环：小块 seek 后恢复更快，
        // 大窗口仍靠多条预读填满；只占内存、不扩硬盘缓存。
        // 可用启动参数 -smbChunkMB / -smbRingMB 做 A/B。
        let chunkSize: Int
        let ringCapacity: Int
        switch priority {
        case .thumbnail:
            chunkSize = 256 * 1024
            ringCapacity = 8
        case .playback:
            let chunkMB = max(1, tuningInt("-smbChunkMB", fallback: 1))
            let ringMB = max(32, tuningInt("-smbRingMB", fallback: 512))
            chunkSize = chunkMB * 1024 * 1024
            ringCapacity = max(8, ringMB * 1024 * 1024 / chunkSize)
        default:
            chunkSize = 1 << 20
            ringCapacity = 24
        }
        Log.info(
            .smb,
            "播放读块 \(chunkSize / 1024)KB × \(ringCapacity) = \(chunkSize * ringCapacity / 1024 / 1024)MB"
        )
        return SMBFileByteSource(
            handle: handle,
            length: size,
            reopen: reopen,
            scheduler: readScheduler,
            priority: priority,
            chunkSize: chunkSize,
            ringCapacity: ringCapacity
        )
    }

    /// 枚举服务器上的共享。部分 Windows 配置不允许普通账号通过 IPC$ 枚举，因此仅作辅助入口。
    public func listShares(host: String, user: String, password: String) async throws -> [SMBShare] {
        let (address, url) = try await prepareEndpoint(input: host)
        Log.info(.smb, "开始枚举共享 host=\(address.raw) user=\(user)")
        let began = Date()

        let credential = URLCredential(user: user, password: password, persistence: .forSession)
        guard let manager = SMB2Manager(url: url, credential: credential) else {
            throw SMBConnectionError.invalidAddress(address.raw)
        }
        manager.timeout = Self.operationTimeout

        do {
            let shares = try await manager.listShares()
            rememberResolvedAddress(address, url: url)
            Log.info(.smb, "共享枚举成功 数量=\(shares.count) 耗时=\(Self.milliseconds(since: began))")
            return shares.map { SMBShare(name: $0.name, comment: $0.comment) }
        } catch {
            Self.logRaw(error)
            let mapped = Self.map(error, host: address.raw, context: .connection)
            Log.error(.smb, "共享枚举失败 \(mapped.localizedDescription)")
            throw mapped
        }
    }

    // MARK: - 诊断

    /// 诊断用：直接探测 TCP 端口，区分「网络被拦」与「协议层失败」。
    public func probeTCP(host: String, port: UInt16 = 445) async -> String {
        let box = ProbeBox()
        return await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                continuation.resume(returning: "端口无效")
                return
            }
            let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
            let queue = DispatchQueue(label: "com.wangzicheng.icemovie.probe")
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    box.finish("TCP \(host):\(port) 可达", continuation, connection)
                case .failed(let error):
                    box.finish("TCP 失败 \(error)", continuation, connection)
                case .waiting(let error):
                    box.finish("TCP 等待 \(error)", continuation, connection)
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 6) {
                box.finish("TCP 超时", continuation, connection)
            }
        }
    }

    /// 连接失败后的补充判定：主机端口是否可达。
    static func isTCPReachable(host: String, port: UInt16, timeout: TimeInterval = 3) async -> Bool {
        let box = ReachabilityBox()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                continuation.resume(returning: false)
                return
            }
            let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
            let queue = DispatchQueue(label: "com.wangzicheng.icemovie.reachability")
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    box.finish(true, continuation, connection)
                case .failed, .waiting:
                    box.finish(false, continuation, connection)
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                box.finish(false, continuation, connection)
            }
        }
    }

    // MARK: - 内部

    /// 归一化地址并重新解析名称。每次连接都先走 DNS；仅在 DNS 短暂失败时
    /// 使用进程内最近成功地址作为重连回退，持久化身份仍是原始主机名（D11）。
    private func prepareEndpoint(input: String) async throws -> (SMBHostAddress, URL) {
        let address: SMBHostAddress
        do {
            address = try SMBHostAddress(input)
        } catch {
            Log.error(.smb, "地址格式无效 input=\(input) \(error.localizedDescription)")
            throw SMBConnectionError.invalidAddress(input)
        }

        Log.info(
            .smb,
            "地址归一化 raw=\(address.raw) host=\(address.host) port=\(address.port.map(String.init) ?? "默认") "
                + "share=\(address.share ?? "-")"
        )
        let endpoint = try await resolvedEndpoint(
            for: address,
            purpose: "连接",
            allowFallback: false
        )
        return (address, endpoint.url)
    }

    /// 首次连接、请求级重连和心跳重连统一走这里，避免重连绕过 IPv4 优先策略。
    /// 回退只允许用于已有会话的重连，且只针对 `EAI_AGAIN` 这类临时 DNS 故障。
    private func resolvedEndpoint(
        for address: SMBHostAddress,
        purpose: String,
        allowFallback: Bool
    ) async throws -> ResolvedEndpoint {
        let began = Date()
        var lastError: Error?
        for (index, delay) in Self.resolutionRetryDelays.enumerated() {
            if delay != .zero {
                try? await Task.sleep(for: delay)
            }
            try Task.checkCancellation()
            do {
                let resolved = try await SMBHostResolver.resolveAsync(address)
                let ordered = SMBHostResolver.orderedAddresses(resolved)
                // 只覆盖 IPv4。AMSMB2 会把 URL.host 直接交给 libsmb2，IPv6
                // 字面量会丢失方括号；没有 IPv4 时继续让 libsmb2 解析主机名。
                let preferredIPv4 = SMBHostResolver.preferredIPv4(ordered)
                guard let url = address.url(hostOverride: preferredIPv4) ?? address.url() else {
                    throw SMBHostResolutionError(
                        host: address.host,
                        status: EAI_NONAME,
                        detail: "解析结果为空"
                    )
                }
                Log.info(
                    .smb,
                    "名称解析成功 purpose=\(purpose) host=\(address.host) -> "
                        + "\(ordered.joined(separator: ",")) 耗时=\(Self.milliseconds(since: began))"
                )
                Log.info(
                    .smb,
                    "连接地址候选 purpose=\(purpose) host=\(address.raw) -> "
                        + "\(preferredIPv4 ?? address.host)"
                )
                return ResolvedEndpoint(url: url, usedFallback: false)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                let attempt = index + 1
                Log.error(
                    .smb,
                    "名称解析失败 purpose=\(purpose) host=\(address.host) "
                        + "尝试=\(attempt)/\(Self.resolutionRetryDelays.count) "
                        + "耗时=\(Self.milliseconds(since: began)) \(error.localizedDescription)"
                )
            }
        }

        let now = Date()
        let transientDNSFailure = (lastError as? SMBHostResolutionError)?.isTransient == true
        if allowFallback,
           transientDNSFailure,
           let cached = resolvedAddressCache.address(
               for: address.host,
               now: now,
               maxAge: Self.resolutionFallbackAge
           ),
           let url = address.url(hostOverride: cached) {
            Log.notice(
                .smb,
                "DNS 临时不可用，使用进程内最近成功地址 purpose=\(purpose) "
                    + "host=\(address.raw) -> \(cached)"
            )
            return ResolvedEndpoint(url: url, usedFallback: true)
        }

        if let resolution = lastError as? SMBHostResolutionError {
            throw SMBConnectionError.nameNotResolved(resolution.host)
        }
        throw lastError ?? SMBConnectionError.nameNotResolved(address.raw)
    }

    private func rememberResolvedAddress(_ address: SMBHostAddress, url: URL) {
        guard let resolvedHost = url.host, !resolvedHost.isEmpty else { return }
        resolvedAddressCache.remember(
            host: address.host,
            address: resolvedHost,
            at: Date()
        )
    }

    static func makeEntry(_ item: [URLResourceKey: Any]) -> SMBEntry? {
        guard let name = item[.nameKey] as? String, !name.isEmpty else { return nil }
        let type = item[.fileResourceTypeKey] as? URLFileResourceType
        let size = (item[.fileSizeKey] as? NSNumber)?.int64Value ?? 0
        let modified = item[.contentModificationDateKey] as? Date
        return SMBEntry(name: name, isDirectory: type == .directory, size: size, modified: modified)
    }

    static func logRaw(_ error: any Error) {
        let raw = error as NSError
        Log.notice(.smb, "原始错误 domain=\(raw.domain) code=\(raw.code) desc=\(raw.localizedDescription)")
    }

    static func map(
        _ error: any Error,
        host: String,
        context: ErrorContext = .fileOperation
    ) -> SMBConnectionError {
        if let smbError = error as? SMBConnectionError {
            return smbError
        }
        let nsError = error as NSError
        let text = nsError.localizedDescription
        let lowered = text.lowercased()

        // libsmb2 把 STATUS_LOGON_FAILURE 映射成 ECONNREFUSED，仅凭 errno 无法与
        // 「端口没开」区分，所以先看原始描述里的 NT 状态，再做 errno 分类。
        if text.contains("LOGON_FAILURE") || text.contains("0xc000006d") {
            return .authenticationFailed(text)
        }

        if context == .fileOperation, isMissingFileError(error) {
            // 旧路径/已移动文件的 ENOENT 不是连接失效，不能触发整条 SMB 重连。
            // 连接阶段的 ENOENT 也可能是共享名错误，仍按可恢复连接错误处理。
            return .fileNotFound(text)
        }

        if text.contains("INVALID_HANDLE") || text.contains("FILE_CLOSED")
            || text.contains("0xc0000008") || text.contains("0xc0000128") {
            return .staleHandle(text)
        }

        if nsError.domain == NSPOSIXErrorDomain {
            switch nsError.code {
            case Int(ECONNREFUSED), Int(ETIMEDOUT), Int(EHOSTUNREACH), Int(ENETUNREACH), Int(ENETDOWN):
                return .unreachable(text)
            case Int(EACCES):
                return .authenticationFailed(text)
            case Int(EPERM):
                // EPERM 在 libsmb2 里通常是「连接阶段同步失败」的兜底值，
                // 并不代表密码错误，单独归类避免误导排查方向。
                return .failed("底层返回 EPERM，多为协议协商或权限问题，而非密码错误")
            default:
                break
            }
        }

        if lowered.contains("logon") || lowered.contains("password") || lowered.contains("credential")
            || lowered.contains("access denied") {
            return .authenticationFailed(text)
        }
        if lowered.contains("resolve") || lowered.contains("name or service") || lowered.contains("nodename") {
            return .nameNotResolved(host)
        }
        return .failed(text)
    }

    static func milliseconds(since date: Date) -> String {
        String(format: "%.0fms", Date().timeIntervalSince(date) * 1000)
    }
}

/// 写入进度回调返回 false 时，AMSMB2 可能已经写完当前整块并正常返回。
/// 用独立标记让 createFile 在 rename 前中止，避免把“已取消”的文件发布为最终文件。
final class ProgressAbortState: @unchecked Sendable {
    private let lock = NSLock()
    private var aborted = false

    var isAborted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return aborted
    }

    func markAborted() {
        lock.lock()
        aborted = true
        lock.unlock()
    }
}

final class ProbeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func finish(
        _ message: String,
        _ continuation: CheckedContinuation<String, Never>,
        _ connection: NWConnection
    ) {
        lock.lock()
        if done {
            lock.unlock()
            return
        }
        done = true
        lock.unlock()
        connection.cancel()
        continuation.resume(returning: message)
    }
}

final class ReachabilityBox: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func finish(
        _ reachable: Bool,
        _ continuation: CheckedContinuation<Bool, Never>,
        _ connection: NWConnection
    ) {
        lock.lock()
        if done {
            lock.unlock()
            return
        }
        done = true
        lock.unlock()
        connection.cancel()
        continuation.resume(returning: reachable)
    }
}
