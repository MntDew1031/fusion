import Foundation
import XCTest
@testable import FusionMac

final class LocalPreviewURLPolicyTests: XCTestCase {

    func testValidLoopbackAddressesWithPorts() {
        let validCases = [
            "http://localhost:3000",
            "http://localhost:5173/app/dashboard?user=dev#top",
            "http://127.0.0.1:8080",
            "http://127.0.0.1:8080/api/v1/health",
            "http://[::1]:8000",
            "http://[::1]:8000/test",
            "https://localhost:8443",
            "https://127.0.0.1:443",
            "localhost:4000",
            "127.0.0.1:3000",
            "  http://localhost:3000  "
        ]

        for raw in validCases {
            let result = LocalPreviewURLPolicy.normalizeAndValidate(raw)
            switch result {
            case .success(let url):
                XCTAssertTrue(LocalPreviewURLPolicy.allowedHosts.contains(url.host?.lowercased() ?? ""))
                XCTAssertTrue(LocalPreviewURLPolicy.allowedSchemes.contains(url.scheme?.lowercased() ?? ""))
                let port = url.port ?? (url.scheme == "https" ? 443 : 80)
                XCTAssertTrue((1...65535).contains(port))
            case .failure(let violation):
                XCTFail("Expected \(raw) to be valid, got: \(violation)")
            }
        }
    }

    func testPublicHTTPSAndSchemeLessWebsites() throws {
        for (input, expected) in [
            ("https://example.com/docs?q=hello#intro", "https://example.com/docs?q=hello#intro"),
            ("example.com/docs", "https://example.com/docs"),
            ("example.com/docs?q=https://other.test", "https://example.com/docs?q=https://other.test"),
            ("example.com:8443/docs", "https://example.com:8443/docs"),
            ("//example.com/docs", "https://example.com/docs"),
            ("localhost:3000/path", "http://localhost:3000/path")
        ] {
            XCTAssertEqual(try LocalPreviewURLPolicy.normalizeAndValidate(input).get().absoluteString, expected)
        }
        let publicURL = URL(string: "https://developer.apple.com/documentation/")!
        XCTAssertEqual(LocalPreviewURLPolicy.validate(publicURL), .success(publicURL))
    }

    func testWebsitesRejectMalformedAuthorityAndEmbeddedCredentials() {
        for input in ["https://", "https:///path", "https://exa mple.com", "https://example.com/line\nnext"] {
            guard case .failure = LocalPreviewURLPolicy.normalizeAndValidate(input) else {
                return XCTFail("Malformed address accepted: \(input)")
            }
        }
        for input in ["https://user:secret@example.com", "https://user@example.com"] {
            XCTAssertEqual(LocalPreviewURLPolicy.normalizeAndValidate(input), .failure(.credentialsNotPermitted))
        }
        for input in ["https://example.com:0", "https://example.com:65536"] {
            guard case .failure(.invalidPort) = LocalPreviewURLPolicy.normalizeAndValidate(input) else {
                return XCTFail("Invalid port accepted")
            }
        }
    }

    @MainActor
    func testPublicWebsiteActionsAndResponsesUseSamePolicy() {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        XCTAssertEqual(session.addressInput, "")
        for address in ["https://example.com", "https://developer.apple.com/documentation", "http://localhost:3000", "http://example.com"] {
            let url = URL(string: address)!
            XCTAssertEqual(session.decidePolicyFor(action: url, isMainFrame: true, isDownload: false, hasTargetFrame: true).policy, .allow)
            XCTAssertEqual(session.decidePolicyFor(response: url, isMainFrame: true, canShowMIMEType: true, contentDisposition: nil).policy, .allow)
        }
        for address in ["file:///tmp/example", "https://user@example.com"] {
            let url = URL(string: address)!
            XCTAssertEqual(session.decidePolicyFor(action: url, isMainFrame: true, isDownload: false, hasTargetFrame: true).policy, .cancel)
            XCTAssertEqual(session.decidePolicyFor(response: url, isMainFrame: true, canShowMIMEType: true, contentDisposition: nil).policy, .cancel)
        }
        session.addressInput = "https://example.com"
        session.recordProvisionalFailure( NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost))
        XCTAssertFalse(session.navigationIssue?.contains("local server") == true)
    }

    func testRejectsCredentialsInURL() {
        let credentialCases = [
            "http://user:password@localhost:3000",
            "http://admin@localhost:8080",
            "https://token:secret@127.0.0.1:443"
        ]

        for raw in credentialCases {
            let result = LocalPreviewURLPolicy.normalizeAndValidate(raw)
            XCTAssertEqual(result, .failure(.credentialsNotPermitted), "Must reject credentials in \(raw)")
        }
    }

    func testAllowsExplicitHTTPWebsitesAndLocalNetworkHosts() {
        let ordinaryHosts = [
            "http://google.com",
            "http://example.org:3000",
            "http://localhost.evil.com:3000",
            "http://evil-localhost:3000",
            "http://10.168.1.1:8080",
            "http://10.0.0.1:3000",
            "http://0.0.0.0:3000",
            "http://127.0.0.2:3000"
        ]

        for raw in ordinaryHosts {
            let result = LocalPreviewURLPolicy.normalizeAndValidate(raw)
            guard case .success = result else {
                return XCTFail("Expected ordinary HTTP navigation for \(raw), got: \(result)")
            }
        }
    }

    func testRejectsForbiddenSchemes() {
        let forbiddenSchemes = [
            "file:///etc/passwd",
            "javascript:alert(1)",
            "data:text/html,<h1>Local</h1>",
            "about:blank",
            "custom://localhost:3000",
            "ws://localhost:3000",
            "ftp://localhost:21"
        ]

        for raw in forbiddenSchemes {
            let result = LocalPreviewURLPolicy.normalizeAndValidate(raw)
            guard case .failure(.invalidScheme) = result else {
                return XCTFail("Expected invalidScheme rejection for \(raw), got: \(result)")
            }
        }
    }

    func testRejectsInvalidPorts() {
        let invalidPorts = [
            "http://localhost:0",
            "http://localhost:65536",
            "http://localhost:100000"
        ]

        for raw in invalidPorts {
            let result = LocalPreviewURLPolicy.normalizeAndValidate(raw)
            guard case .failure(.invalidPort) = result else {
                return XCTFail("Expected invalidPort rejection for \(raw), got: \(result)")
            }
        }
    }

    func testRejectsEmptyOrMalformedInput() {
        XCTAssertEqual(LocalPreviewURLPolicy.normalizeAndValidate(""), .failure(.malformedURL))
        XCTAssertEqual(LocalPreviewURLPolicy.normalizeAndValidate("   "), .failure(.malformedURL))
        XCTAssertEqual(LocalPreviewURLPolicy.normalizeAndValidate("localhost:notaport"), .failure(.malformedURL))
    }

    func testDirectURLValidation() {
        let valid = URL(string: "http://localhost:3000/app")!
        XCTAssertEqual(LocalPreviewURLPolicy.validate(valid), .success(valid))

        let publicHTTP = URL(string: "http://example.com:3000")!
        XCTAssertEqual(LocalPreviewURLPolicy.validate(publicHTTP), .success(publicHTTP))

        let creds = URL(string: "http://user:pass@localhost:3000")!
        XCTAssertEqual(LocalPreviewURLPolicy.validate(creds), .failure(.credentialsNotPermitted))
    }
    @MainActor
    func testUnsafeResponseRefusalSurvivesPolicyFailureButNotARealConnectionFailure() {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        let decision = session.decidePolicyFor(response: URL(string: "file:///tmp/private"),
            isMainFrame: true, canShowMIMEType: true, contentDisposition: "attachment")
        let issue = try! XCTUnwrap(decision.issue)
        session.recordPolicyIssue(issue)
        session.recordProvisionalFailure( NSError(domain: "WebKitErrorDomain", code: 102))
        XCTAssertEqual(session.navigationIssue, issue)
        session.recordProvisionalFailure( NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost))
        XCTAssertTrue(session.navigationIssue?.contains("Could not load address") == true)
    }

    @MainActor
    func testNewNavigationClearsPreviousPolicyRefusal() {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        session.recordPolicyIssue("Downloads are not supported in Local Preview.")
        session.recordNavigationStart()
        XCTAssertNil(session.navigationIssue)
        session.recordProvisionalFailure( NSError(domain: "WebKitErrorDomain", code: 102))
        XCTAssertTrue(session.navigationIssue?.hasPrefix("Could not load address:") == true)
    }

    @MainActor
    func testPolicyCancellationDoesNotReshowDismissedIssueOrOverwriteNewerIssue() {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        for currentIssue in [nil, "A newer actionable issue"] as [String?] {
            session.recordPolicyIssue("Download refused")
            session.navigationIssue = currentIssue
            session.recordProvisionalFailure( NSError(domain: "WebKitErrorDomain", code: 102))
            XCTAssertEqual(session.navigationIssue, currentIssue)
        }
        session.recordPolicyIssue("Download refused")
        session.recordProvisionalFailure( NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost))
        session.recordProvisionalFailure( NSError(domain: "WebKitErrorDomain", code: 102))
        XCTAssertTrue(session.navigationIssue?.hasPrefix("Could not load address:") == true)
    }

}
