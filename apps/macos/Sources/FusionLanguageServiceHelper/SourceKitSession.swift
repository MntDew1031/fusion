import Darwin
import Foundation
import FusionLanguageServiceProtocol
import FusionSourceKitBridge

struct HelperReply: Encodable {
    let version = 1
    let generation: UUID
    let id: UInt64
    let documentID: UUID?
    let revision: UInt64?
    var status = "ok"
    var error: String?
    var completions: [Completion]?
    var diagnostics: [Diagnostic]?
    var truncated: Bool?
    struct Span: Encodable { let offset: Int; let length: Int }
    struct Completion: Encodable {
        let label: String; let insertText: String
        let replaceOffset: Int; let replaceLength: Int
        let placeholders: [Span]
    }
    struct Diagnostic: Encodable {
        let message: String; let severity: String
        let offset: Int; let length: Int
    }
    init(_ request: FusionLanguageServiceRequest) {
        generation = request.generation; id = request.id
        documentID = request.documentID; revision = request.revision
    }
}

/// Development helper only. The production launcher/retained authority contract
/// is still pending independent review. No GUI caller launches this executable.
final class SourceKitSession {
    enum Failure: String, Error { case invalidState, documentLimit, invalidRequest, sourcekitFailed, invalidResponse, unsupportedCancellation }
    private struct Document { let path: String; let revision: UInt64; let text: String }
    private let client: OpaquePointer
    private let rootPath: String
    private let sdk: URL, resource: URL, cache: URL
    private var generation: UUID?
    private var lastID: UInt64 = 0
    private var documents: [UUID: Document] = [:]
    private(set) var shouldExit = false

    init(library: URL, root: URL, sdk: URL, resource: URL, cache: URL) throws {
        guard let canonical = realpath(root.path, nil) else { throw Failure.invalidRequest }
        rootPath = String(cString: canonical); free(canonical)
        guard rootPath != "/" else { throw Failure.invalidRequest }
        self.sdk = sdk; self.resource = resource; self.cache = cache
        var client: OpaquePointer?
        guard fusion_sk_open(library.path, &client) == 0, let client else { throw Failure.sourcekitFailed }
        self.client = client
    }
    deinit { fusion_sk_close(client) }

    func handle(_ request: FusionLanguageServiceRequest) throws -> HelperReply {
        // A generation or ID protocol violation terminates the channel instead
        // of emitting a response that could be matched to another session.
        guard !shouldExit, request.id > lastID,
              generation == nil || generation == request.generation else { throw Failure.invalidRequest }
        lastID = request.id
        var reply = HelperReply(request)
        do {
            if request.method == .initialize {
                guard generation == nil else { throw Failure.invalidState }
                generation = request.generation
                return reply
            }
            guard generation != nil else { throw Failure.invalidState }
            switch request.method {
            case .initialize: throw Failure.invalidState
            case .shutdown:
                shouldExit = true // Process shutdown tears down all open buffers.
            case .cancel:
                // Synchronous SourceKit cannot guarantee cancellation. Never
                // claim a cancelled computation here. The native session must
                // discard stale replies or enforce its deadline via owned stop.
                throw Failure.unsupportedCancellation
            case .open:
                guard let id = request.documentID, documents[id] == nil,
                      let revision = request.revision, let text = request.text,
                      let relative = request.relativePath else { throw Failure.invalidState }
                let path = try canonicalSourcePath(relative)
                guard !documents.values.contains(where: { $0.path == path }) else {
                    throw Failure.invalidRequest
                }
                guard documents.count < 8,
                      documents.values.reduce(0, { $0 + $1.text.utf8.count }) + text.utf8.count <= 8 * 1024 * 1024 else {
                    throw Failure.documentLimit
                }
                try perform("source.request.editor.open", path: path, text: text) { _ in () }
                documents[id] = Document(path: path, revision: revision, text: text)
            case .change:
                guard let id = request.documentID, let old = documents[id],
                      let revision = request.revision, revision > old.revision, let text = request.text else {
                    throw Failure.invalidState
                }
                let retained = documents.values.reduce(0, { $0 + $1.text.utf8.count }) - old.text.utf8.count
                guard retained + text.utf8.count <= 8 * 1024 * 1024 else { throw Failure.documentLimit }
                try perform("source.request.editor.replacetext", path: old.path, text: text,
                    extra: "key.offset: 0\nkey.length: \(old.text.utf8.count)\n", compilerArgs: false) { _ in () }
                documents[id] = Document(path: old.path, revision: revision, text: text)
            case .close, .completion, .diagnostics:
                guard let id = request.documentID, let document = documents[id],
                      request.revision == document.revision else { throw Failure.invalidState }
                if request.method == .close {
                    try perform("source.request.editor.close", path: document.path, compilerArgs: false) { _ in () }
                    documents.removeValue(forKey: id)
                } else if request.method == .completion {
                    let bytes = Array(document.text.utf8)
                    guard let offset = request.offset, boundary(offset, bytes) else { throw Failure.invalidRequest }
                    var result = try perform("source.request.codecomplete", path: document.path, text: document.text,
                                             extra: "key.offset: \(offset)\n") { value in
                        try completionItems(value, offset: offset, bytes: bytes)
                    }
                    // SourceKit can return no results after an unfinished name. Query
                    // its start on the same revision, then map only exact prefix
                    // matches back to the original caret-bound replacement contract.
                    if result.2 == 0, let prefixStart = Self.completionPrefixStart(offset: offset, bytes: bytes) {
                        result = try perform("source.request.codecomplete", path: document.path, text: document.text,
                                             extra: "key.offset: \(prefixStart)\n") { value in
                            try completionItems(value, offset: prefixStart, bytes: bytes, originalCaret: offset)
                        }
                    }
                    reply.completions = result.0; reply.truncated = result.1
                } else {
                    let result = try perform("source.request.diagnostics", path: document.path) { value in
                        try diagnosticItems(value, document: document)
                    }
                    reply.diagnostics = result.0; reply.truncated = result.1
                }
            }
        } catch let failure as Failure {
            reply.status = "error"; reply.error = failure.rawValue
            // A failed SourceKit operation can leave its in-memory buffer state
            // uncertain. Return an error, then end this helper; never acknowledge
            // an edit or continue serving an assumed document revision.
            if failure == .sourcekitFailed || failure == .invalidResponse { shouldExit = true }
        }
        return reply
    }

    private func canonicalSourcePath(_ relative: String) throws -> String {
        let candidate = rootPath + "/" + relative
        let path: String
        if let resolved = realpath(candidate, nil) {
            path = String(cString: resolved); free(resolved)
        } else {
            // New unsaved files may not exist. Their containing directory must
            // exist and resolve inside the project; no directory is created.
            guard errno == ENOENT else { throw Failure.invalidRequest }
            var metadata = stat()
            // A dangling symlink is an existing path, not a new unsaved file.
            // Never replace its unresolved target with the lexical link name.
            guard lstat(candidate, &metadata) != 0, errno == ENOENT,
                  let parent = realpath((candidate as NSString).deletingLastPathComponent, nil) else {
                throw Failure.invalidRequest
            }
            path = String(cString: parent) + "/" + (candidate as NSString).lastPathComponent
            free(parent)
        }
        // Foundation file URLs can display /private/tmp as /tmp. SourceKit uses
        // the filesystem spelling; retain POSIX canonical strings end to end.
        guard path.hasPrefix(rootPath + "/") else { throw Failure.invalidRequest }
        return path
    }

    private func quoted(_ string: String) throws -> String {
        String(decoding: try JSONEncoder().encode(string), as: UTF8.self)
    }
    private func perform<T>(_ method: String, path: String, text: String? = nil, extra: String = "",
                            compilerArgs: Bool = true, body: (FusionSKValue) throws -> T) throws -> T {
        // Method/key names are compile-time strings from the closed switch above;
        // user source and paths are quoted data, never interpolated YAML syntax.
        var yaml = "key.request: \(method)\nkey.name: \(try quoted(path))\nkey.sourcefile: \(try quoted(path))\n"
        if let text { yaml += "key.sourcetext: \(try quoted(text))\n" }
        yaml += extra
        if compilerArgs {
            #if arch(arm64)
            let target = "arm64-apple-macosx14.0"
            #else
            let target = "x86_64-apple-macosx14.0"
            #endif
            let arguments = [path, "-target", target, "-sdk", sdk.path, "-resource-dir", resource.path,
                             "-module-cache-path", cache.path]
            yaml += "key.compilerargs:\n" + (try arguments.map { "  - \(try quoted($0))\n" }).joined()
        }
        guard yaml.utf8.count <= 16 * 1024 * 1024 else { throw Failure.invalidRequest }
        var response: UnsafeMutableRawPointer?
        guard fusion_sk_request(client, yaml, &response) == 0, let response else { throw Failure.sourcekitFailed }
        defer { fusion_sk_dispose(client, response) }
        return try body(fusion_sk_value(client, response))
    }
    private func member(_ value: FusionSKValue, _ key: String) -> FusionSKValue { fusion_sk_member(client, value, key) }
    private func string(_ value: FusionSKValue, limit: Int = 8192) throws -> String {
        let count = fusion_sk_string_length(client, value)
        guard count <= limit, let pointer = fusion_sk_string_pointer(client, value),
              let string = String(bytes: UnsafeRawBufferPointer(start: pointer, count: count), encoding: .utf8),
              !string.contains("\0") else { throw Failure.invalidResponse }
        return string
    }
    private func integer(_ value: FusionSKValue) throws -> Int {
        guard fusion_sk_type(client, value) == 3,
              let result = Int(exactly: fusion_sk_integer(client, value)) else { throw Failure.invalidResponse }
        return result
    }
    private func boundary(_ offset: Int, _ bytes: [UInt8]) -> Bool {
        offset >= 0 && offset <= bytes.count && (offset == bytes.count || bytes[offset] & 0xC0 != 0x80)
    }
    static func completionPrefixStart(offset: Int, bytes: [UInt8]) -> Int? {
        func initial(_ byte: UInt8) -> Bool {
            byte == 95 || (65...90).contains(byte) || (97...122).contains(byte)
        }
        func continuation(_ byte: UInt8) -> Bool { initial(byte) || (48...57).contains(byte) }
        // Do not reinterpret a partial Unicode/backtick identifier or replace
        // beyond the request caret when it is in the middle of a name.
        guard offset > 0, offset <= bytes.count,
              offset == bytes.count || (!continuation(bytes[offset]) && bytes[offset] < 128 && bytes[offset] != 96) else { return nil }
        var start = offset
        while start > 0, continuation(bytes[start - 1]) {
            guard offset - start < 128 else { return nil }
            start -= 1
        }
        guard start < offset, initial(bytes[start]),
              start == 0 || (bytes[start - 1] < 128 && bytes[start - 1] != 96 && bytes[start - 1] != 36) else { return nil }
        return start
    }
    static func admitsPrefixCompletion(insertion: String, erase: Int, prefix: ArraySlice<UInt8>) -> Bool {
        erase == 0 && !prefix.isEmpty && insertion.utf8.starts(with: prefix)
    }
    private func completionItems(_ response: FusionSKValue, offset: Int, bytes: [UInt8], originalCaret: Int? = nil) throws -> ([HelperReply.Completion], Bool, Int) {
        let results = member(response, "key.results")
        guard fusion_sk_type(client, results) == 2 else { throw Failure.invalidResponse }
        let count = fusion_sk_count(client, results)
        var items: [HelperReply.Completion] = []
        for index in 0..<min(count, 256) {
            let value = fusion_sk_at(client, results, index)
            let label = try string(member(value, "key.description"))
            let insertion = try normalizedPlaceholders(string(member(value, "key.sourcetext")))
            let erase = try integer(member(value, "key.num_bytes_to_erase"))
            guard erase >= 0, erase <= offset, boundary(offset - erase, bytes) else { throw Failure.invalidResponse }
            if let caret = originalCaret {
                guard Self.admitsPrefixCompletion(insertion: insertion.0, erase: erase, prefix: bytes[offset..<caret]) else { continue }
                items.append(.init(label: label, insertText: insertion.0, replaceOffset: offset,
                                   replaceLength: caret - offset, placeholders: insertion.1))
                continue
            }
            items.append(.init(label: label, insertText: insertion.0, replaceOffset: offset - erase,
                               replaceLength: erase, placeholders: insertion.1))
        }
        return (items, count > 256, count)
    }
    private func normalizedPlaceholders(_ source: String) throws -> (String, [HelperReply.Span]) {
        var rest = source[...], result = ""
        var spans: [HelperReply.Span] = []
        while let start = rest.range(of: "<#") {
            guard let end = rest[start.upperBound...].range(of: "#>"), spans.count < 32 else { throw Failure.invalidResponse }
            result += rest[..<start.lowerBound]
            spans.append(.init(offset: result.utf8.count, length: 5))
            result += "value" // Plain editable placeholder; native UI must select it.
            rest = rest[end.upperBound...]
        }
        result += rest
        guard !result.contains("#>") else { throw Failure.invalidResponse }
        return (result, spans)
    }
    private func diagnosticItems(_ response: FusionSKValue, document: Document) throws -> ([HelperReply.Diagnostic], Bool) {
        let results = member(response, "key.diagnostics")
        guard fusion_sk_type(client, results) == 2 else { throw Failure.invalidResponse }
        let count = fusion_sk_count(client, results), bytes = Array(document.text.utf8)
        var items: [HelperReply.Diagnostic] = [], truncated = count > 512
        for index in 0..<min(count, 512) {
            let value = fusion_sk_at(client, results, index)
            let path = try string(member(value, "key.filepath"), limit: 8192)
            guard path == document.path else { truncated = true; continue }
            let message = try string(member(value, "key.description"))
            let rawSeverity = try string(member(value, "key.severity"), limit: 128)
            let severity: String
            switch rawSeverity {
            case "source.diagnostic.severity.error": severity = "error"
            case "source.diagnostic.severity.warning": severity = "warning"
            case "source.diagnostic.severity.note": severity = "note"
            default: throw Failure.invalidResponse
            }
            let ranges = member(value, "key.ranges")
            let offset: Int, length: Int
            if fusion_sk_count(client, ranges) > 0 {
                let range = fusion_sk_at(client, ranges, 0)
                offset = try integer(member(range, "key.offset")); length = try integer(member(range, "key.length"))
            } else {
                let line = try integer(member(value, "key.line")), column = try integer(member(value, "key.column"))
                guard line > 0, column > 0 else { throw Failure.invalidResponse }
                var currentLine = 1, start = 0
                for i in bytes.indices where currentLine < line {
                    if bytes[i] == 10 { currentLine += 1; start = i + 1 }
                }
                guard currentLine == line, column - 1 <= bytes.count - start else { throw Failure.invalidResponse }
                offset = start + column - 1; length = 0
            }
            guard offset >= 0, length >= 0, offset <= bytes.count, length <= bytes.count - offset,
                  boundary(offset, bytes), boundary(offset + length, bytes) else { throw Failure.invalidResponse }
            items.append(.init(message: message, severity: severity, offset: offset, length: length))
        }
        return (items, truncated)
    }
}
