import Foundation
import XCTest
@testable import FusionMac

final class NativeBrowserPrivateNetworkTests: XCTestCase {
    func testPrivateLiteralAndLocalNameClassification() throws {
        for address in [
            "http://localhost:3000", "http://LOCALHOST./", "http://app.localhost/",
            "http://printer.local/", "http://nas.home.arpa/", "http://printer/",
            "http://10.1.2.3/", "http://172.16.0.1/", "http://172.31.255.254/",
            "http://192.168.0.1/", "http://100.64.0.1/", "http://100.127.255.254/",
            "http://169.254.5.1/", "http://127.0.0.1/", "http://127.1/",
            "http://0x7f000001/", "http://0177.0.0.1/", "http://2130706433/",
            "http://[::1]/", "http://[fc00::1]/", "http://[fd12::1]/",
            "http://[fe80::1]/", "http://[fec0::1]/", "http://[::ffff:192.168.1.1]/",
            "http://[64:ff9b::192.168.1.1]/", "http://[2002:c0a8:0101::1]/"
        ] {
            let url = try XCTUnwrap(URL(string: address), address)
            XCTAssertTrue(NativeBrowserPrivateNetwork.isPrivate(url), address)
        }
    }

    func testPublicLiteralAndNameClassification() throws {
        for address in [
            "https://example.com/", "http://localhost.evil.com/", "http://8.8.8.8/",
            "http://172.32.0.1/", "http://100.128.0.1/", "http://169.255.0.1/",
            "http://[2001:4860:4860::8888]/"
        ] {
            let url = try XCTUnwrap(URL(string: address), address)
            XCTAssertFalse(NativeBrowserPrivateNetwork.isPrivate(url), address)
        }
    }

    func testOnlyExactHumanOrProjectHostCounts() throws {
        let home = try XCTUnwrap(URL(string: "http://192.168.1.23:3000/path"))
        XCTAssertTrue(NativeBrowserPrivateNetwork.explicitlyNamesHost(
            of: home, inUserMessage: "Please check 192.168.1.23 for me", projectAddresses: []))
        XCTAssertTrue(NativeBrowserPrivateNetwork.explicitlyNamesHost(
            of: home, inUserMessage: "", projectAddresses: ["http://192.168.1.23:9000/project"]))
        XCTAssertFalse(NativeBrowserPrivateNetwork.explicitlyNamesHost(
            of: home, inUserMessage: "Use the home network", projectAddresses: []))
        XCTAssertFalse(NativeBrowserPrivateNetwork.explicitlyNamesHost(
            of: home, inUserMessage: "Check 192.168.1.230", projectAddresses: ["http://192.168.1.2/"]))
        XCTAssertFalse(NativeBrowserPrivateNetwork.explicitlyNamesHost(
            of: home, inUserMessage: "See https://example.com/192.168.1.23", projectAddresses: []))
        XCTAssertFalse(NativeBrowserPrivateNetwork.explicitlyNamesHost(
            of: home, inUserMessage: "See 192.168.1.23.evil.com", projectAddresses: []))
        XCTAssertFalse(NativeBrowserPrivateNetwork.explicitlyNamesHost(
            of: home, inUserMessage: "See evil.com/192.168.1.23", projectAddresses: []))
    }

    func testCanonicalNumericAndIPv6MentionsMatchOnlyTheirAddress() throws {
        let loopback = try XCTUnwrap(URL(string: "http://127.0.0.1:8080"))
        XCTAssertTrue(NativeBrowserPrivateNetwork.explicitlyNamesHost(
            of: loopback, inUserMessage: "Open 127.1", projectAddresses: []))
        XCTAssertTrue(NativeBrowserPrivateNetwork.explicitlyNamesHost(
            of: loopback, inUserMessage: "Open http://0x7f000001:3000", projectAddresses: []))
        XCTAssertFalse(NativeBrowserPrivateNetwork.explicitlyNamesHost(
            of: loopback, inUserMessage: "Open 127.0.0.2", projectAddresses: []))
        let ipv6 = try XCTUnwrap(URL(string: "http://[fe80::1]/"))
        XCTAssertTrue(NativeBrowserPrivateNetwork.explicitlyNamesHost(
            of: ipv6, inUserMessage: "Use http://[fe80:0:0:0:0:0:0:1]/", projectAddresses: []))
        XCTAssertTrue(NativeBrowserPrivateNetwork.explicitlyNamesHost(
            of: ipv6, inUserMessage: "Open fe80::1", projectAddresses: []))
        XCTAssertFalse(NativeBrowserPrivateNetwork.explicitlyNamesHost(
            of: ipv6, inUserMessage: "Use http://[fe80::2]/", projectAddresses: []))
    }

    func testCanonicalHostCopiesAreStableAcrossEquivalentForms() throws {
        XCTAssertEqual(NativeBrowserPrivateNetwork.canonicalHost(of: URL(string: "http://127.1/")!), "127.0.0.1")
        XCTAssertEqual(NativeBrowserPrivateNetwork.canonicalHost(of: URL(string: "http://0x7f000001/")!), "127.0.0.1")
        XCTAssertEqual(NativeBrowserPrivateNetwork.canonicalHost(of: URL(string: "http://PRINTER.LOCAL./")!), "printer.local")
        XCTAssertEqual(NativeBrowserPrivateNetwork.canonicalHost(of: URL(string: "http://[fe80:0:0:0:0:0:0:1]/")!), "fe80::1")
    }
}
