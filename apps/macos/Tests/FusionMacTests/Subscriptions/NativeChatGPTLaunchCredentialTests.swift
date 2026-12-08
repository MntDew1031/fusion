import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeChatGPTLaunchCredentialTests: XCTestCase {
    func testCredentialExpiresBeforeDelayedSpawn() async throws {
        let fixture = try NativeChatGPTSessionFixture()
        _ = try await fixture.signIn()
        let admission = try await fixture.session.prepareRun(modelID: "new-model", minimumValidity: 10)
        let credential = try await fixture.session.consumeLaunchCredential(admission)
        fixture.clock.advance(51)
        XCTAssertThrowsError(try makeChild(credential: credential))
        await fixture.session.settle(admission.id, confirmed: true)
    }

    func testDisconnectAndUncertainSettlementRevokeNotYetSpawnedCredentials() async throws {
        for disconnect in [true, false] {
            let fixture = try NativeChatGPTSessionFixture()
            _ = try await fixture.signIn()
            let first = try await fixture.session.prepareRun(modelID: "new-model", minimumValidity: 10)
            let firstCredential = try await fixture.session.consumeLaunchCredential(first)
            let second = try await fixture.session.prepareRun(modelID: "new-model", minimumValidity: 10)
            let secondCredential = try await fixture.session.consumeLaunchCredential(second)
            if disconnect {
                do { try await fixture.session.disconnect(); XCTFail("Unsettled captures forgotten") } catch {}
            } else {
                await fixture.session.settle(first.id, confirmed: false)
            }
            XCTAssertThrowsError(try makeChild(credential: firstCredential))
            XCTAssertThrowsError(try makeChild(credential: secondCredential))
            await fixture.session.settle(first.id, confirmed: true)
            await fixture.session.settle(second.id, confirmed: true)
            try await fixture.session.disconnect()
        }
    }

    func testCapturedCredentialIsRedactedAndReachesOnlyOneChild() async throws {
        let fixture = try NativeChatGPTSessionFixture(accessToken: "synthetic-child-token")
        _ = try await fixture.signIn()
        let admission = try await fixture.session.prepareRun(modelID: "new-model", minimumValidity: 10)
        let credential = try await fixture.session.consumeLaunchCredential(admission)
        XCTAssertEqual(String(describing: credential), "NativeChatGPTLaunchCredential([redacted])")
        XCTAssertEqual(String(reflecting: credential), "NativeChatGPTLaunchCredential([redacted])")
        let child = try makeChild(credential: credential, environment: ["LANG": "C"])
        addTeardownBlock { await child.retireWithoutReaper(); child.closePipesAfterIOJoined() }
        let output = try await collect(child)
        XCTAssertEqual(output["token"], "synthetic-child-token")
        XCTAssertEqual(output["environmentBearer"], "absent")
        XCTAssertEqual(output["LANG"], "C")
        XCTAssertEqual(output["arguments"], "-c")
        let exit = await child.waitForExit(timeout: .seconds(2))
        XCTAssertEqual(exit, .exited(0))
        child.closePipesAfterIOJoined()
        XCTAssertEqual(child.physicalCleanupState, .settled)
        XCTAssertThrowsError(try makeChild(credential: credential)) {
            XCTAssertEqual($0 as? NativeCodexTransportError, .invalidRequest)
        }
        do { _ = try await fixture.session.consumeLaunchCredential(admission); XCTFail("Admission replayed") } catch {}
        await fixture.session.settle(admission.id, confirmed: true)
    }

    func testGenericEnvironmentCannotSupplyBearerAndOrdinaryValuesKeepTheirLimit() async throws {
        for environment in [["ACCESS_TOKEN": "synthetic-bypass"], ["LANG": String(repeating: "a", count: 4097)]] {
            XCTAssertThrowsError(try makeChild(environment: environment)) {
                XCTAssertEqual($0 as? NativeCodexTransportError, .invalidRequest)
            }
        }
        let child = try makeChild(environment: ["LANG": String(repeating: "a", count: 4096)])
        addTeardownBlock { await child.retireWithoutReaper(); child.closePipesAfterIOJoined() }
        let output = try await collect(child)
        XCTAssertEqual(output["token"], "absent")
        XCTAssertEqual(output["LANG"]?.utf8.count, 4096)
        let exit = await child.waitForExit(timeout: .seconds(2))
        XCTAssertEqual(exit, .exited(0))
        child.closePipesAfterIOJoined()
    }

    func testBearerRetainsItsSeparate64KiBBound() async throws {
        let token = String(repeating: "a", count: 65_536)
        let fixture = try NativeChatGPTSessionFixture(accessToken: token)
        _ = try await fixture.signIn()
        let admission = try await fixture.session.prepareRun(modelID: "new-model", minimumValidity: 10)
        let credential = try await fixture.session.consumeLaunchCredential(admission)
        let child = try makeChild(credential: credential)
        addTeardownBlock { await child.retireWithoutReaper(); child.closePipesAfterIOJoined() }
        let output = try await collect(child)
        XCTAssertEqual(output["token"], token)
        XCTAssertEqual(output["environmentBearer"], "absent")
        let exit = await child.waitForExit(timeout: .seconds(2))
        XCTAssertEqual(exit, .exited(0))
        child.closePipesAfterIOJoined()
        await fixture.session.settle(admission.id, confirmed: true)

        for invalid in [token + "a", "synthetic\0token", "synthetic\ntoken", ""] {
            let invalidFixture = try NativeChatGPTSessionFixture(accessToken: invalid)
            do { _ = try await invalidFixture.signIn(); XCTFail("Invalid bearer admitted") } catch {}
        }
    }

    func testFailedSpawnLeavesCredentialUnsentAndCallerMustSettleAdmission() async throws {
        let fixture = try NativeChatGPTSessionFixture()
        _ = try await fixture.signIn()
        let admission = try await fixture.session.prepareRun(modelID: "new-model", minimumValidity: 10)
        let credential = try await fixture.session.consumeLaunchCredential(admission)
        let resources = NativeCodexChildResources(lifetime: nil, closeSpawnDescriptor: { Darwin.close($0) })
        let missing = URL(fileURLWithPath: "/private/tmp/fusion-missing-siwc-child-" + UUID().uuidString)
        XCTAssertThrowsError(try NativeCodexChildProcess(executable: missing, arguments: [],
            directory: URL(fileURLWithPath: "/private/tmp"), resources: resources)) {
            XCTAssertEqual($0 as? NativeCodexTransportError, .launchFailed)
        }
        XCTAssertEqual(resources.cleanupState, .settled)
        XCTAssertEqual(try credential.takeAccessTokenForSpawn(), "synthetic-access")
        XCTAssertThrowsError(try credential.takeAccessTokenForSpawn()) {
            XCTAssertEqual($0 as? NativeCodexTransportError, .invalidRequest)
        }
        do { try await fixture.session.disconnect(); XCTFail("Unsettled launch forgotten") } catch {}
        await fixture.session.settle(admission.id, confirmed: true)
        try await fixture.session.disconnect()
        let state = await fixture.session.state
        XCTAssertEqual(state, .signedOut)
    }

    private func makeChild(credential: NativeChatGPTLaunchCredential? = nil,
                           environment: [String: String] = [:]) throws -> NativeCodexChildProcess {
        // Fake child only. The production client supplies this frame only
        // after verifying the running image and completing initialize.
        let frame = try credential.map { try NativeCodexProtocol.Request.ephemeralChatGPTBearer($0).envelope(id: 1) }
        let read = frame == nil ? "'absent'" : "json.loads(sys.stdin.readline())['params']['apiKey']"
        let child = try NativeCodexChildProcess(executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-c", "import json,os,sys; print(json.dumps({'token':\(read),'environmentBearer':os.environ.get('ACCESS_TOKEN','absent'),'LANG':os.environ.get('LANG','absent'),'arguments':' '.join(sys.argv)}))"],
            directory: URL(fileURLWithPath: "/private/tmp"), environment: environment)
        if let frame { try child.write(frame) }
        return child
    }

    private func collect(_ child: NativeCodexChildProcess) async throws -> [String: String] {
        let data = try await Task.detached {
            var data = Data()
            while let chunk = try child.readChunk() {
                data.append(chunk)
                guard data.count <= 70_000 else { throw NativeCodexTransportError.outputLimit }
            }
            return data
        }.value
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
    }
}
