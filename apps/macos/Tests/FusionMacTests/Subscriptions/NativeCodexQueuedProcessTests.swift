import Darwin
import Foundation
import XCTest
@testable import FusionMac

@MainActor final class NativeCodexQueuedProcessTests: XCTestCase {
    #if DEBUG
    func test75FProductionAccountQueuesSeparateGrantsThroughSameFakeAppServerPath() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-75f-codex-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let script = root.appendingPathComponent("app-server.py")
        try Self.server.write(to: script, atomically: true, encoding: .utf8)
        let fd = Darwin.open(root.appendingPathComponent("account.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw NativeCodexTransportError.launchFailed }
        let lease = NativeCodexStateLease(fd)
        let launch = NativeCodexAccountLaunch(arguments: ["-p", "(version 1)(allow default)",
            "/usr/bin/python3", "-u", script.path], directory: root,
            environment: ["HOME": root.path, "TMPDIR": root.path, "PATH": "/usr/bin:/bin"], lease: lease)
        // Use both production factories: only the executable/launch state are
        // synthetic. No vendor CLI, provider, credentials or private home exists.
        let account = NativeCodexAccountClient(launch: launch)
        let store = NativeCodexSubscriptionStore(factory: { account }, openBrowser: { _ in false })
        let a = try await NativeSharedWorkspaceFixture(), b = try await NativeSharedWorkspaceFixture()
        try "GRANT_A_ONLY".write(to: a.root.appendingPathComponent("same.txt"), atomically: true, encoding: .utf8)
        try "GRANT_B_ONLY".write(to: b.root.appendingPathComponent("same.txt"), atomically: true, encoding: .utf8)
        addTeardownBlock {
            await store.disconnect()
            await MainActor.run { a.cleanUp(); b.cleanUp() }
            try? FileManager.default.removeItem(at: root)
        }
        store.reconnectSavedAccount()
        try await wait { store.isConnected && store.hasLoadedModels && !store.loadingModels }
        let connection = try XCTUnwrap(store.chatAdmissionID)
        let runtime = try XCTUnwrap(store.makeChatRuntime() as? NativeCodexChatRuntime)
        func prepare(_ label: String, workspace: NativeWorkspaceRunBinding) throws -> NativePreparedRuntimeRun {
            let request = try NativeRuntimeGenerateRequest(requestID: label, prompt: label,
                provider: .init(kind: .codex, providerId: "codex", modelId: "fixture", baseUrl: ""),
                timeout: .seconds(10), subscriptionConnectionID: connection)
            return try runtime.prepareRun(for: request, toolHandler: nil,
                subscriptionBinding: .init(requestID: label, subscriptionConnectionID: connection,
                    workspace: workspace, isCurrent: { true }), workspaceBinding: nil)
        }
        let first = try prepare("A", workspace: a.binding)
        let firstConsumer = Task { try await collect(first.events()) }
        try await wait { FileManager.default.fileExists(atPath: root.appendingPathComponent("started-A").path) }
        let second = try prepare("B", workspace: b.binding)
        let waitingSeen = QueuedProcessFlag()
        let secondConsumer = Task {
            var text = ""
            for try await event in second.events() {
                if case .waitingForConnection(.codex) = event { waitingSeen.mark() }
                if case .completed(let value, _, _) = event { text = value }
            }
            return text
        }
        try await wait { waitingSeen.value }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("started-B").path))
        try Data().write(to: root.appendingPathComponent("release-A"))
        let firstText = try await firstConsumer.value, secondText = try await secondConsumer.value
        XCTAssertEqual(firstText, "GRANT_A_ONLY")
        XCTAssertEqual(secondText, "GRANT_B_ONLY")
        try await waitAsync {
            let firstState = await first.cleanup(.finish), secondState = await second.cleanup(.finish)
            return firstState == .settled && secondState == .settled
        }
        XCTAssertTrue(first.acknowledgeCleanup()); XCTAssertTrue(second.acknowledgeCleanup())
        // A late cancellation is bound to A's retired owner, even though the
        // fake server deliberately reused the same thread/turn/call identifiers.
        first.requestCancellation()
        XCTAssertTrue(store.isConnected)
        XCTAssertTrue(b.binding.publicationFence.authorize(grantID: b.host.grantID))
        await store.disconnect()
        XCTAssertEqual(store.cleanupState, .settled)
        XCTAssertFalse(lease.isHeld)
    }

    private func collect(_ stream: AsyncThrowingStream<NativeRuntimeEvent, Error>) async throws -> String {
        var text = ""
        for try await event in stream { if case .completed(let value, _, _) = event { text = value } }
        return text
    }
    private func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<1_000 { if predicate() { return }; try await Task.sleep(for: .milliseconds(5)) }
        throw NativeCodexTransportError.timedOut
    }
    private func waitAsync(_ predicate: () async -> Bool) async throws {
        for _ in 0..<1_000 { if await predicate() { return }; try await Task.sleep(for: .milliseconds(5)) }
        throw NativeCodexTransportError.timedOut
    }
    private static let server = #"""
import json,os,pathlib,sys,time
thread='same-thread'; turn='same-turn'; label=None; tool=None
def emit(value): print(json.dumps(value),flush=True)
def note(method,fields): emit({'method':method,'params':dict({'threadId':thread,'turnId':turn},**fields)})
for line in sys.stdin:
 request=json.loads(line); method=request.get('method'); params=request.get('params',{})
 if method=='initialize': result={'codexHome':os.getcwd(),'platformFamily':'unix','platformOs':'macos','userAgent':'fixture'}
 elif method=='initialized': continue
 elif method=='account/read': result={'account':{'type':'chatgpt','planType':'plus'}}
 elif method=='model/list': result={'data':[{'id':'fixture','model':'fixture','displayName':'Fixture'}]}
 elif method=='thread/start':
  result={'thread':{'id':thread,'ephemeral':True},'model':'fixture','cwd':os.getcwd(),'approvalPolicy':'never','runtimeWorkspaceRoots':[],'sandbox':{'type':'readOnly','networkAccess':False}}
 elif method=='turn/start':
  label=json.loads(params['input'][0]['text'])[-1]['content']
  pathlib.Path('started-'+label).touch()
  emit({'id':request['id'],'result':{'turn':{'id':turn,'status':'inProgress'}}})
  note('turn/started',{'turn':{'id':turn,'status':'inProgress'}})
  if label=='A':
   while not pathlib.Path('release-A').exists(): time.sleep(.01)
  tool={'id':'same-call','type':'dynamicToolCall','tool':'fusion_readFile','namespace':'fusion','arguments':{'path':'same.txt'},'status':'inProgress','contentItems':None,'success':None}
  note('item/started',{'item':tool})
  emit({'id':'same-server-request','method':'item/tool/call','params':{'threadId':thread,'turnId':turn,'callId':'same-call','tool':'fusion_readFile','namespace':'fusion','arguments':{'path':'same.txt'}}})
  continue
 elif method=='thread/unsubscribe': result={'status':'unsubscribed'}
 elif method is None and request.get('id')=='same-server-request':
  result=request.get('result',{}); projected=json.dumps(result)
  expected='GRANT_'+label+'_ONLY'; text=expected if expected in projected else 'WRONG_GRANT'
  tool.update(status='completed',success=result.get('success'),contentItems=result.get('contentItems'))
  note('item/completed',{'item':tool})
  note('item/started',{'item':{'id':'same-agent','type':'agentMessage','text':''}})
  note('item/agentMessage/delta',{'itemId':'same-agent','delta':text})
  agent={'id':'same-agent','type':'agentMessage','text':text}
  note('item/completed',{'item':agent})
  note('turn/completed',{'turn':{'id':turn,'status':'completed','itemsView':'summary','items':[agent]}})
  continue
 else: result={}
 emit({'id':request['id'],'result':result})
"""#
    #endif
}

private final class QueuedProcessFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var seen = false
    var value: Bool { lock.withLock { seen } }
    func mark() { lock.withLock { seen = true } }
}
