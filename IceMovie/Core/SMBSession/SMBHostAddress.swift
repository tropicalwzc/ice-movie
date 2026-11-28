import Foundation

public enum SMBAddressError: LocalizedError, Equatable, Sendable {
    case empty
    case invalid(String)
    case invalidPort(String)

    public var errorDescription: String? {
        switch self {
        case .empty:
            "地址不能为空"
        case .invalid(let value):
            "地址格式无效：\(value)"
        case .invalidPort(let value):
            "端口无效：\(value)"
        }
    }
}

/// 归一化后的 SMB 主机地址。
///
/// `raw` 保留用户填写的原始形式（仅去掉首尾空白），作为连接记录与钥匙串的身份；
/// `host` / `port` / `share` / `path` 只用于建立会话与导航，不写回记录。
public struct SMBHostAddress: Equatable, Sendable {
    public let raw: String
    public let host: String
    public let port: Int?
    public let share: String?
    public let path: String

    public init(_ input: String) throws {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SMBAddressError.empty }

        var working = trimmed
        if working.lowercased().hasPrefix("smb://") {
            working = String(working.dropFirst("smb://".count))
        }
        guard !working.isEmpty else { throw SMBAddressError.invalid(input) }

        let parts = working.split(
            separator: "/",
            maxSplits: 2,
            omittingEmptySubsequences: false
        )
        var authority = String(parts.first ?? "")
        let share: String?
        if parts.count > 1, !parts[1].isEmpty {
            share = String(parts[1]).removingPercentEncoding ?? String(parts[1])
        } else {
            share = nil
        }
        let path: String
        if parts.count > 2 {
            let joined = parts[2...].joined(separator: "/")
            path = joined.removingPercentEncoding ?? joined
        } else {
            path = ""
        }

        // 去掉可能出现的 user@host 前缀；凭据单独传递，不参与地址身份。
        if let at = authority.lastIndex(of: "@") {
            authority = String(authority[authority.index(after: at)...])
        }
        guard !authority.isEmpty else { throw SMBAddressError.invalid(input) }

        var host = authority
        var port: Int?

        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]") else {
                throw SMBAddressError.invalid(input)
            }
            host = String(authority[authority.index(after: authority.startIndex)..<close])
            let remainder = authority[authority.index(after: close)...]
            if remainder.hasPrefix(":") {
                let text = String(remainder.dropFirst())
                guard let value = Int(text), (1...65535).contains(value) else {
                    throw SMBAddressError.invalidPort(text)
                }
                port = value
            }
        } else {
            let colonCount = authority.filter { $0 == ":" }.count
            if colonCount == 1, let colon = authority.lastIndex(of: ":") {
                let text = String(authority[authority.index(after: colon)...])
                if let value = Int(text) {
                    guard (1...65535).contains(value) else {
                        throw SMBAddressError.invalidPort(text)
                    }
                    host = String(authority[..<colon])
                    port = value
                }
            }
            // 多个冒号按裸 IPv6 处理，不加端口。
        }

        host = host
            .trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
            .lowercased()
        guard !host.isEmpty else { throw SMBAddressError.invalid(input) }

        self.raw = trimmed
        self.host = host
        self.port = port
        self.share = share
        self.path = path
    }

    /// 传给 `SMB2Manager` 的 URL。只含主机与端口，不把共享/路径塞进去。
    /// `hostOverride` 只用于本次连接，不改变用户保存的原始地址身份。
    public func url(hostOverride: String? = nil) -> URL? {
        let effectiveHost = hostOverride ?? host
        var text = "smb://"
        if effectiveHost.contains(":") {
            text += "[\(effectiveHost)]"
        } else {
            text += effectiveHost
        }
        if let port {
            text += ":\(port)"
        }
        return URL(string: text)
    }

    public var endpointDescription: String {
        if let port {
            "\(host):\(port)"
        } else {
            host
        }
    }
}

/// 带系统错误码的解析失败，供连接层记录 `EAI_AGAIN` 等可诊断信息。
public struct SMBHostResolutionError: LocalizedError, Sendable, Equatable {
    public let host: String
    public let status: Int32
    public let detail: String

    public init(host: String, status: Int32, detail: String) {
        self.host = host
        self.status = status
        self.detail = detail
    }

    public var errorDescription: String? {
        "名称解析失败 host=\(host) status=\(status) \(detail)"
    }

    public var isTransient: Bool {
        status == EAI_AGAIN
    }
}

/// 进程内最近成功地址。只在 DNS 暂时不可用时作为重连回退，
/// 持久化身份仍是用户输入的原始主机名。
public struct SMBResolvedAddressCache: Sendable {
    public struct Entry: Sendable, Equatable {
        public let address: String
        public let recordedAt: Date

        public init(address: String, recordedAt: Date) {
            self.address = address
            self.recordedAt = recordedAt
        }
    }

    private var entries: [String: Entry] = [:]

    public init() {}

    public mutating func remember(host: String, address: String, at date: Date) {
        entries[host.lowercased()] = Entry(address: address, recordedAt: date)
    }

    public func address(
        for host: String,
        now: Date,
        maxAge: TimeInterval
    ) -> String? {
        guard let entry = entries[host.lowercased()],
              now.timeIntervalSince(entry.recordedAt) >= 0,
              now.timeIntervalSince(entry.recordedAt) <= maxAge else {
            return nil
        }
        return entry.address
    }

    public mutating func removeAll() {
        entries.removeAll()
    }
}

/// 名称解析。解析失败与连接失败必须给出不同错误，便于用户判断是改地址还是查网络。
public enum SMBHostResolver {
    public static func resolve(_ address: SMBHostAddress) throws -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP

        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(address.host, nil, &hints, &result)
        defer {
            if let result {
                freeaddrinfo(result)
            }
        }

        guard status == 0 else {
            throw SMBHostResolutionError(
                host: address.host,
                status: status,
                detail: String(cString: gai_strerror(status))
            )
        }

        var addresses: [String] = []
        var cursor = result
        while let info = cursor {
            defer { cursor = info.pointee.ai_next }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let code = getnameinfo(
                info.pointee.ai_addr,
                info.pointee.ai_addrlen,
                &buffer,
                socklen_t(buffer.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            if code == 0 {
                let value = String(cString: buffer)
                if !value.isEmpty, !addresses.contains(value) {
                    addresses.append(value)
                }
            }
        }

        guard !addresses.isEmpty else {
            throw SMBHostResolutionError(
                host: address.host,
                status: EAI_NONAME,
                detail: "没有可用地址"
            )
        }
        return addresses
    }

    /// 连接候选顺序：全局 IPv4、其他 IPv4、全局 IPv6、链路本地 IPv6。
    public static func orderedAddresses(_ addresses: [String]) -> [String] {
        var seen = Set<String>()
        let unique = addresses.filter { !$0.isEmpty && seen.insert($0).inserted }
        let ipv4 = unique.filter { $0.contains(".") && !$0.contains(":") }
        let ipv4Primary = ipv4.filter { !$0.hasPrefix("169.254.") && !$0.hasPrefix("127.") }
        let ipv4Fallback = ipv4.filter { !ipv4Primary.contains($0) }
        let ipv6 = unique.filter { $0.contains(":") }
        let ipv6Primary = ipv6.filter { !$0.lowercased().hasPrefix("fe80:") }
        let ipv6Fallback = ipv6.filter { !ipv6Primary.contains($0) }
        return ipv4Primary + ipv6Primary + ipv4Fallback + ipv6Fallback
    }

    /// 只在最优先地址是 IPv4 时返回覆盖值；全局 IPv6 优先于 APIPA，
    /// 避免把 libsmb2 强制到不可路由的 169.254 地址。
    public static func preferredIPv4(_ addresses: [String]) -> String? {
        guard let first = orderedAddresses(addresses).first,
              first.contains("."), !first.contains(":") else {
            return nil
        }
        return first
    }

    /// 在后台线程执行阻塞的 `getaddrinfo`，避免占用 Swift 并发线程。
    public static func resolveAsync(_ address: SMBHostAddress) async throws -> [String] {
        try await Task.detached(priority: .utility) {
            try resolve(address)
        }.value
    }
}
