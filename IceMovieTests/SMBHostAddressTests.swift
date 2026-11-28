import Foundation
@testable import SMBSession
import XCTest

final class SMBHostAddressTests: XCTestCase {
    func testIPv4Literal() throws {
        let address = try SMBHostAddress("192.168.5.2")
        XCTAssertEqual(address.raw, "192.168.5.2")
        XCTAssertEqual(address.host, "192.168.5.2")
        XCTAssertNil(address.port)
        XCTAssertEqual(address.url()?.absoluteString, "smb://192.168.5.2")
    }

    func testLocalNamePreservesInputForm() throws {
        let address = try SMBHostAddress("  TROPICAL-ADVPC.local  ")
        XCTAssertEqual(address.raw, "TROPICAL-ADVPC.local", "连接记录必须保留用户输入形式")
        XCTAssertEqual(address.host, "tropical-advpc.local")
        XCTAssertNil(address.share)
    }

    func testBareHostname() throws {
        let address = try SMBHostAddress("nas")
        XCTAssertEqual(address.host, "nas")
        XCTAssertEqual(address.url()?.absoluteString, "smb://nas")
    }

    func testSchemePortShareAndPath() throws {
        let address = try SMBHostAddress("smb://nas.local:1445/Animi/迷宫饭/第01集")
        XCTAssertEqual(address.host, "nas.local")
        XCTAssertEqual(address.port, 1445)
        XCTAssertEqual(address.share, "Animi")
        XCTAssertEqual(address.path, "迷宫饭/第01集")
        XCTAssertEqual(address.url()?.absoluteString, "smb://nas.local:1445")
    }

    func testBareIPv6IsBracketedForURL() throws {
        let address = try SMBHostAddress("fe80::1")
        XCTAssertEqual(address.host, "fe80::1")
        XCTAssertNil(address.port)
        XCTAssertEqual(address.url()?.absoluteString, "smb://[fe80::1]")
    }

    func testBracketedIPv6WithPort() throws {
        let address = try SMBHostAddress("[fe80::1]:445")
        XCTAssertEqual(address.host, "fe80::1")
        XCTAssertEqual(address.port, 445)
        XCTAssertEqual(address.url()?.absoluteString, "smb://[fe80::1]:445")
    }

    func testCredentialPrefixIsNotPartOfHost() throws {
        let address = try SMBHostAddress("wzc@nas.local")
        XCTAssertEqual(address.host, "nas.local")
    }

    func testEmptyOrWhitespaceThrows() {
        XCTAssertThrowsError(try SMBHostAddress("")) { error in
            XCTAssertEqual(error as? SMBAddressError, .empty)
        }
        XCTAssertThrowsError(try SMBHostAddress("   "))
    }

    func testInvalidPortThrows() {
        XCTAssertThrowsError(try SMBHostAddress("nas.local:70000")) { error in
            XCTAssertEqual(error as? SMBAddressError, .invalidPort("70000"))
        }
    }

    func testResolvedAddressOrderPrefersStableIPv4() {
        let ordered = SMBHostResolver.orderedAddresses([
            "fe80::1",
            "169.254.2.3",
            "192.168.5.2",
            "10.0.0.8",
            "2001:db8::5",
        ])
        XCTAssertEqual(ordered, [
            "192.168.5.2",
            "10.0.0.8",
            "2001:db8::5",
            "169.254.2.3",
            "fe80::1",
        ])
    }

    func testIPv6HostnameIsNotDowngradedToAPIPA() {
        XCTAssertNil(
            SMBHostResolver.preferredIPv4(["169.254.2.3", "2001:db8::5"]),
            "没有稳定 IPv4 时应保留主机名，让 libsmb2 处理 IPv6"
        )
        XCTAssertEqual(
            SMBHostResolver.preferredIPv4(["169.254.2.3", "192.168.5.2"]),
            "192.168.5.2"
        )
    }

    func testResolvedAddressCacheOnlyWithinMaxAge() {
        let now = Date(timeIntervalSince1970: 1_000)
        var cache = SMBResolvedAddressCache()
        cache.remember(host: "Tropical-ADVPC.lan", address: "192.168.5.2", at: now)

        XCTAssertEqual(
            cache.address(for: "tropical-advpc.lan", now: now.addingTimeInterval(60), maxAge: 300),
            "192.168.5.2"
        )
        XCTAssertNil(
            cache.address(for: "tropical-advpc.lan", now: now.addingTimeInterval(301), maxAge: 300)
        )
    }

    func testMissingFileDoesNotTriggerSMBSessionReconnect() {
        let error = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))
        let mapped = SMBClient.map(error, host: "tropical-advpc.lan")
        guard case .fileNotFound = mapped else {
            return XCTFail("文件不存在应映射为 fileNotFound，实际 \(mapped)")
        }
        XCTAssertFalse(mapped.isRecoverable)
    }

    func testConnectionPathKeepsENOENTRecoverableAsShareFailure() {
        let error = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))
        let mapped = SMBClient.map(error, host: "tropical-advpc.lan", context: .connection)
        guard case .failed = mapped else {
            return XCTFail("连接阶段 ENOENT 可能是共享暂不可用，应保持可恢复连接错误")
        }
        XCTAssertTrue(mapped.isRecoverable)
    }

    func testMapPreservesResolutionFailureCategory() {
        let source = SMBConnectionError.nameNotResolved("tropical-advpc.lan")
        let mapped = SMBClient.map(source, host: "tropical-advpc.lan")
        XCTAssertEqual(mapped.localizedDescription, source.localizedDescription)
        XCTAssertFalse(mapped.isRecoverable)
    }

    func testHostOverrideDoesNotChangeSavedAddressIdentity() throws {
        let address = try SMBHostAddress("smb://tropical-advpc.lan:1445/Animi")
        XCTAssertEqual(
            address.url(hostOverride: "192.168.5.2")?.absoluteString,
            "smb://192.168.5.2:1445"
        )
        XCTAssertEqual(address.raw, "smb://tropical-advpc.lan:1445/Animi")
        XCTAssertEqual(address.host, "tropical-advpc.lan")
    }
}
