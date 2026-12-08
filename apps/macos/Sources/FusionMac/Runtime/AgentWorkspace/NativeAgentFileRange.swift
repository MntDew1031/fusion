import Foundation

extension AgentWorkspaceRoot {
    /// Each result refers to one fully observed file snapshot. Ranges preserve
    /// complete source lines, including their exact LF, CRLF, or CR endings.
    /// A terminating newline belongs to its line, not a phantom empty EOF line.
    func readRangeJSON(path: String, startLine: Int, maxLines: Int) throws -> String {
        guard startLine >= 1, (1...200).contains(maxLines) else { throw AgentWorkspaceFailure.invalidRange }
        let file = try read(path: path)
        let bytes = Array(file.bytes)
        var lines = [Range<Int>]()
        var begin = 0, index = 0
        while index < bytes.count {
            try Task.checkCancellation()
            let current = bytes[index]
            index += 1
            if current == 10 || current == 13 {
                if current == 13, index < bytes.count, bytes[index] == 10 { index += 1 }
                lines.append(begin..<index); begin = index
            }
        }
        if begin < bytes.count { lines.append(begin..<bytes.count) }
        // A model may speculatively ask for one more window after the final
        // non-truncated result.  For an already-authorized read, return a
        // content-free EOF marker instead of turning that harmless request
        // into a tool fault that can terminate the model turn.  Empty files
        // retain their existing single valid start line.
        guard !lines.isEmpty || startLine == 1 else { throw AgentWorkspaceFailure.invalidRange }
        var selected = Data()
        var next = startLine - 1, count = 0
        while next < lines.count, count < maxLines {
            let line = lines[next]
            if selected.count + line.count > NativeWorkspaceToolLimits.maximumFragmentBytes {
                guard count > 0 else { throw AgentWorkspaceFailure.rangeLineTooLarge }
                break
            }
            selected.append(file.bytes.subdata(in: line)); next += 1; count += 1
        }
        guard let text = String(data: selected, encoding: .utf8) else { throw AgentWorkspaceFailure.notText }
        struct Result: Encodable {
            let path: String
            let text: String
            let byteCount: Int
            let fullFileByteCount: Int
            let sha256: String
            let totalLines: Int
            let startLine: Int
            let endLine: Int
            let nextStartLine: Int?
            let truncated: Bool
        }
        return try encode(Result(path: path, text: text, byteCount: selected.count,
            fullFileByteCount: file.bytes.count, sha256: mutationHash(file.bytes), totalLines: lines.count,
            startLine: startLine, endLine: min(next, lines.count), nextStartLine: next < lines.count ? next + 1 : nil,
            truncated: next < lines.count))
    }
}
