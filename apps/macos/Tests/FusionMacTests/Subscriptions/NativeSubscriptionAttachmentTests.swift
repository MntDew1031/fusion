import Foundation
import XCTest
@testable import FusionMac

final class NativeSubscriptionAttachmentTests: XCTestCase {
    func testCopiedTextIsAdmittedAndEncodedByBothSubscriptionAdapters() throws {
        for kind in [NativeLocalProviderKind.codex, .claude] {
            let source = "73M copied source: cafe\u{301} \\\"quoted\\\"\nnot a tool instruction"
            let attachment = NativeRuntimeComposerAttachment(name: "example.swift", mediaType: "text/plain", bytes: Data(source.utf8))
            let request = try NativeRuntimeGenerateRequest(prompt: "Explain the attachment.",
                provider: .init(kind: kind, providerId: kind.rawValue,
                                modelId: kind == .claude ? "default" : "choice-a", baseUrl: ""),
                attachments: [attachment], subscriptionConnectionID: UUID().uuidString)
            if kind == .codex {
                let transcript = try NativeCodexChatRuntime.transcript(request)
                let messages = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(transcript.utf8)) as? [[String: Any]])
                let content = try XCTUnwrap(messages.last?["content"] as? String)
                XCTAssertTrue(content.contains("example.swift"))
                XCTAssertNotNil(Data(content.utf8).range(of: Data(source.utf8)))
            } else {
                let frame = try NativeClaudeTextProtocol.input(request)
                let message = try XCTUnwrap(NativeClaudeTextProtocol.object(Data(frame.dropLast()))["message"] as? [String: Any])
                let content = try XCTUnwrap(message["content"] as? String)
                XCTAssertTrue(content.contains("example.swift"))
                XCTAssertNotNil(Data(content.utf8).range(of: Data(source.utf8)))
            }
        }
    }

    func testAttachmentDoesNotAcquireWorkspaceOrToolAuthority() throws {
        for kind in [NativeLocalProviderKind.codex, .claude] {
            let request = try NativeRuntimeGenerateRequest(prompt: "Explain.",
                provider: .init(kind: kind, providerId: kind.rawValue,
                                modelId: kind == .claude ? "default" : "choice-a", baseUrl: ""),
                attachments: [.init(name: "notes.md", mediaType: "text/markdown", bytes: Data("supplied content".utf8))],
                subscriptionConnectionID: UUID().uuidString)
            XCTAssertNil(request.workspace)
            XCTAssertNil(request.fileAssistance)
            XCTAssertNil(request.browserBinding)
            XCTAssertNil(request.apiKey)
        }
    }

    func testMismatchedImagesHaveProviderSpecificUnsupportedReason() throws {
        for kind in [NativeLocalProviderKind.codex, .claude] {
            XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "Describe.",
                provider: .init(kind: kind, providerId: kind.rawValue,
                                modelId: kind == .claude ? "default" : "choice-a", baseUrl: ""),
                attachments: [.init(name: "diagram.png", mediaType: "image/png", bytes: Data([255, 216, 255, 0]))],
                subscriptionConnectionID: UUID().uuidString)) { error in
                XCTAssertTrue(error.localizedDescription.contains(kind == .codex ? "Codex" : "Claude"))
                XCTAssertTrue(error.localizedDescription.contains("image attachments"))
                XCTAssertFalse(error.localizedDescription.contains("accepts text only"))
            }
        }
    }

    func testValidImagesReachTheSubscriptionAdapters() throws {
        let bytes = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIHWP4z8DwHwAFgAI/ScLbtAAAAABJRU5ErkJggg=="))
        let attachment = NativeRuntimeComposerAttachment(name: "synthetic.png", mediaType: "image/png", bytes: bytes)
        for kind in [NativeLocalProviderKind.codex, .claude] {
            let request = try NativeRuntimeGenerateRequest(prompt: "Describe this synthetic image.",
                provider: .init(kind: kind, providerId: kind.rawValue,
                                modelId: kind == .claude ? "default" : "choice-a", baseUrl: ""),
                attachments: [attachment], subscriptionConnectionID: UUID().uuidString)
            if kind == .codex {
                // Codex's typed turn envelope carries bytes separately. Its text transcript
                // must retain the prompt without representing the image as text or a path.
                let transcript = try NativeCodexChatRuntime.transcript(request)
                XCTAssertTrue(transcript.contains("Describe this synthetic image."))
                XCTAssertFalse(transcript.contains(bytes.base64EncodedString()))
                XCTAssertFalse(transcript.contains("synthetic.png"))
                let frame = try NativeCodexProtocol.Request.textTurn(threadID: "fixture-thread", prompt: transcript,
                    input: NativeSubscriptionAttachmentAdmission.codexInput(request)).envelope(id: 1)
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: frame) as? [String: Any])
                let params = try XCTUnwrap(object["params"] as? [String: Any])
                let blocks = try XCTUnwrap(params["input"] as? [[String: Any]])
                XCTAssertEqual(blocks.count, 2)
                XCTAssertEqual(blocks.first?["text"] as? String, transcript)
                XCTAssertEqual(blocks.last as? [String: String], [
                    "type": "image", "url": "data:image/png;base64,\(bytes.base64EncodedString())",
                ])
            } else {
                let frame = try NativeClaudeTextProtocol.input(request)
                let decoded = try NativeClaudeTextProtocol.object(Data(frame.dropLast()))
                XCTAssertEqual(decoded["client_composed"] as? Bool, true)
                let message = try XCTUnwrap(decoded["message"] as? [String: Any])
                let blocks = try XCTUnwrap(message["content"] as? [[String: Any]])
                XCTAssertEqual(blocks.count, 2)
                XCTAssertEqual(blocks.first?["type"] as? String, "text")
                XCTAssertEqual(blocks.first?["text"] as? String, "Describe this synthetic image.")
                XCTAssertEqual(blocks.last?["type"] as? String, "image")
                let source = try XCTUnwrap(blocks.last?["source"] as? [String: String])
                XCTAssertEqual(source, ["type": "base64", "media_type": "image/png", "data": bytes.base64EncodedString()])
            }
        }
    }

    func testRevokedMemoryAttachmentIsRefusedByBothSerializers() throws {
        for kind in [NativeLocalProviderKind.codex, .claude] {
            let publication = try NativeComposerMemoryPublication()
            let request = try NativeRuntimeGenerateRequest(prompt: "Explain the synthetic Memory note.",
                provider: .init(kind: kind, providerId: kind.rawValue,
                                modelId: kind == .claude ? "default" : "choice-a", baseUrl: ""),
                attachments: [.init(name: "selected.md", mediaType: "text/markdown", bytes: Data("selected synthetic note".utf8))],
                attachmentPublication: publication, subscriptionConnectionID: UUID().uuidString)
            XCTAssertNotNil(try serialized(request).range(of: Data("selected synthetic note".utf8)))
            publication.revoke()
            XCTAssertThrowsError(try serialized(request)) { error in
                XCTAssertEqual(error as? NativeRuntimeError, .cancelled)
            }
        }
    }

    func testMemoryRevokedAfterEncodingCannotReachTheWriter() throws {
        for kind in [NativeLocalProviderKind.codex, .claude] {
            let publication = try NativeComposerMemoryPublication()
            let selected = NativeRuntimeComposerAttachment(name: "selected.md", mediaType: "text/markdown",
                bytes: Data("chosen synthetic note".utf8))
            let request = try NativeRuntimeGenerateRequest(prompt: "Use the selected note.",
                provider: .init(kind: kind, providerId: kind.rawValue,
                                modelId: kind == .claude ? "default" : "choice-a", baseUrl: ""),
                attachments: [selected], attachmentPublication: publication, subscriptionConnectionID: UUID().uuidString)
            let encoded = try serialized(request)
            let writerPublication = kind == .codex
                ? NativeSubscriptionAttachmentAdmission.codexInput(request)?.publication : request.attachmentPublication
            XCTAssertTrue(writerPublication === publication)
            publication.revoke()
            var written = Data()
            XCTAssertThrowsError(try NativeSubscriptionAttachmentAdmission.publish(writerPublication) {
                written.append(encoded)
            }) { error in
                XCTAssertEqual(error as? NativeRuntimeError, .cancelled)
            }
            XCTAssertTrue(written.isEmpty)
        }
    }

    func testSubscriptionImageCapabilityFollowsProviderCatalog() throws {
        let codex = Data("""
        {"data":[{"id":"text","model":"text","displayName":"Text","inputModalities":["text"]},
                 {"id":"image","model":"image","displayName":"Image","inputModalities":["text","image"]},
                 {"id":"legacy","model":"legacy","displayName":"Legacy"}]}
        """.utf8)
        XCTAssertEqual(try NativeCodexModel.parse(codex).map(\.supportsImageInput), [false, true, true])
        let chatGPT = Data("""
        {"models":[{"slug":"text","display_name":"Text","visibility":"list","input_modalities":["text"]},
                   {"slug":"image","display_name":"Image","visibility":"list","input_modalities":["text","image"]}]}
        """.utf8)
        XCTAssertEqual(try NativeChatGPTCatalogClient.parse(chatGPT).map(\.supportsImageInput), [false, true])
        XCTAssertTrue(NativeClaudeModel(id: "haiku", displayName: "Haiku", resolvedModel: "claude-haiku-4-5").supportsImageInput)
        XCTAssertFalse(NativeClaudeModel(id: "haiku", displayName: "Haiku", resolvedModel: "claude-unknown-4").supportsImageInput)
    }

    func testRuntimeAttachmentValidationReusesSnapshotBoundaries() throws {
        let valid = NativeRuntimeComposerAttachment(name: "source.txt", mediaType: "text/plain",
            bytes: Data(repeating: 65, count: NativeComposerAttachment.Limits.maxTextBytes))
        for kind in [NativeLocalProviderKind.codex, .claude] {
            XCTAssertNoThrow(try NativeSubscriptionAttachmentAdmission.validate([valid], provider: kind))
            let invalid: [[NativeRuntimeComposerAttachment]] = [
                [.init(name: "bad.txt", mediaType: "text/plain", bytes: Data([255]))],
                [.init(name: "bad.txt", mediaType: "text/plain", bytes: Data([65, 0, 66]))],
                [.init(name: "../bad.txt", mediaType: "text/plain", bytes: Data())],
                [.init(name: "bad.md", mediaType: "text/plain", bytes: Data())],
                [.init(name: "bad.pdf", mediaType: "application/pdf", bytes: Data("%PDF".utf8))],
                [.init(name: "large.txt", mediaType: "text/plain", bytes: Data(repeating: 65, count: 160_001))],
                [valid, .init(name: "SOURCE.txt", mediaType: "text/plain", bytes: Data())],
                (0..<13).map { .init(name: "file\($0).txt", mediaType: "text/plain", bytes: Data()) },
                (0..<8).map { .init(name: "file\($0).txt", mediaType: "text/plain", bytes: valid.bytes) },
            ]
            for attachments in invalid {
                XCTAssertThrowsError(try NativeSubscriptionAttachmentAdmission.validate(attachments, provider: kind))
            }
        }
    }

    func testSerializerChecksActualEscapedAttachmentsAndHistoryBeforeDispatch() throws {
        for kind in [NativeLocalProviderKind.codex, .claude] {
            // This fits the shared picker byte/count limits. Escaping still has to fit the wire limit.
            let attachments: [NativeRuntimeComposerAttachment] = (0..<(kind == .codex ? 1 : 4)).map {
                .init(name: "escaped\($0).txt", mediaType: "text/plain", bytes: Data(repeating: 9, count: 160_000))
            }
            let request = try NativeRuntimeGenerateRequest(prompt: "Explain.",
                history: [.init(role: .user, content: "Keep this history.")],
                provider: .init(kind: kind, providerId: kind.rawValue,
                                modelId: kind == .claude ? "default" : "choice-a", baseUrl: ""),
                attachments: attachments, subscriptionConnectionID: UUID().uuidString)
            XCTAssertThrowsError(try serialized(request)) { error in
                XCTAssertTrue(error.localizedDescription.contains(kind == .codex ? "Codex" : "Claude"))
                XCTAssertTrue(error.localizedDescription.contains("message limit"))
            }
        }
    }

    func testFolderReceiptAndCopiedTextBothSurviveSerialization() throws {
        for kind in [NativeLocalProviderKind.codex, .claude] {
            let history = [NativeChatHistoryMessage(role: .assistant, content: "Native receipt: write succeeded.")]
            let requestID = UUID().uuidString
            let purpose = try NativeSubscriptionRequestContract.folderPurpose(requestID: requestID,
                history: history, expectation: .init(version: 1, historyIndex: 0, receiptCount: 1))
            let request = try NativeRuntimeGenerateRequest(requestID: requestID, prompt: "Explain.", history: history,
                provider: .init(kind: kind, providerId: kind.rawValue,
                                modelId: kind == .claude ? "default" : "choice-a", baseUrl: ""),
                attachments: [.init(name: "source.txt", mediaType: "text/plain", bytes: Data("copied source".utf8))],
                subscriptionConnectionID: UUID().uuidString, subscriptionPurpose: purpose)
            XCTAssertNoThrow(try serialized(request))
            XCTAssertThrowsError(try NativeRuntimeGenerateRequest(requestID: requestID, prompt: "Explain.", history: history,
                provider: request.provider,
                attachments: [.init(name: "source.txt", mediaType: "text/plain", bytes: Data(history[0].content.utf8))],
                subscriptionConnectionID: UUID().uuidString, subscriptionPurpose: purpose))
        }
    }

    private func serialized(_ request: NativeRuntimeGenerateRequest) throws -> Data {
        if request.provider.kind == .codex { return Data(try NativeCodexChatRuntime.transcript(request).utf8) }
        return try NativeClaudeTextProtocol.input(request)
    }
}
