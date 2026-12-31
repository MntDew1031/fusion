import Foundation
import FusionCore
import SwiftUI

typealias NativeMemoryCitationReceipt = NativeChatMemoryCitationReceipt

extension NativeChatMemoryCitationReceipt {
    private static let syntax = #/\[Memory: ([^\]\r\n]{1,240})\]/#

    static func userCitationPaths(in text: String) -> [String] {
        var paths: [String] = []
        for match in text.matches(of: syntax) {
            let path = String(match.output.1)
            guard validPath(path), !paths.contains(where: { $0.utf8.elementsEqual(path.utf8) }) else { continue }
            paths.append(path)
            if paths.count == 32 { break }
        }
        return paths
    }

    static func capture(vaultID: UUID, paths: [String], text: String) -> Self? {
        // Paged answers render plain text without active memory citations.
        guard text.utf8.count <= ChatMessagePages.pageBytes else { return nil }
        let eligible = paths.filter {
            validPath($0) && (try? NativeMemoryGalaxySnapshotReader.validatePath(
                $0.split(separator: "/").map(String.init), directory: false, vaultTypes: true)) != nil
        }
        guard let receipt = try? Self(vaultID: vaultID, paths: eligible) else { return nil }
        var cited: [String] = []
        _ = ChatMarkdownParser.parse(text).presentingMemoryCitations(receipt) { path in
            if !cited.contains(where: { $0.utf8.elementsEqual(path.utf8) }) { cited.append(path) }
        }
        guard let retained = try? Self(vaultID: vaultID, paths: cited),
              (try? NativeChatMessageRecord(role: .assistant, content: text, memoryCitation: retained)) != nil else {
            return nil
        }
        return retained
    }

    func permits(_ path: String, vaultID: UUID?) -> Bool {
        vaultID == self.vaultID && paths.contains { $0.utf8.elementsEqual(path.utf8) }
    }

    static func path(from url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              url.baseURL == nil, components.scheme == "fusion-memory", components.host == "citation",
              components.path.isEmpty, components.user == nil, components.password == nil,
              components.port == nil, components.fragment == nil, let parts = components.queryItems,
              parts.count == 1, parts[0].name == "path", let path = parts[0].value,
              validPath(path) else { return nil }
        return path
    }

    private static func link(_ path: String) -> URL? {
        var url = URLComponents()
        url.scheme = "fusion-memory"
        url.host = "citation"
        url.queryItems = [URLQueryItem(name: "path", value: path)]
        return url.url
    }

    static func present(_ source: AttributedString, receipt: Self?,
                        verifiedPath: ((String) -> Void)? = nil) -> AttributedString {
        var output = AttributedString()
        let visible = String(source.characters)
        var start = source.startIndex
        for match in visible.matches(of: syntax) {
            guard let range = Range(match.range, in: source) else { continue }
            output += source[start..<range.lowerBound]
            var citation = AttributedString(source[range])
            if citation.runs.allSatisfy({ $0.inlinePresentationIntent?.contains(.code) != true }) {
                citation.link = nil
                let path = String(match.output.1)
                if let receipt, receipt.permits(path, vaultID: receipt.vaultID),
                   validPath(path) {
                    citation.link = link(path)
                    verifiedPath?(path)
                } else {
                    citation += AttributedString(" (unverified)")
                }
            }
            output += citation
            start = range.upperBound
        }
        output += source[start...]
        return output
    }
}

extension ChatMarkdownDocument {
    func presentingMemoryCitations(_ receipt: NativeMemoryCitationReceipt?,
                                  verifiedPath: ((String) -> Void)? = nil) -> Self {
        let present = { NativeMemoryCitationReceipt.present($0, receipt: receipt, verifiedPath: verifiedPath) }
        return .init(blocks: blocks.map { block in
            switch block {
            case .heading(let level, let content): .heading(level: level, content: present(content))
            case .paragraph(let content): .paragraph(present(content))
            case .list(let items): .list(items: items.map {
                .init(marker: $0.marker, content: present($0.content),
                      indentation: $0.indentation, taskComplete: $0.taskComplete)
            })
            case .blockQuote(let quote): .blockQuote(.init(lines: quote.lines.map {
                .init(depth: $0.depth, content: present($0.content))
            }))
            case .table(let table): .table(.init(headers: table.headers.map(present),
                alignments: table.alignments, rows: table.rows.map { $0.map(present) }))
            case .code, .inertToolCall, .plain: block
            }
        }, sources: sources, codePaths: codePaths)
    }
}

struct NativeMemoryCitationRequest: Equatable {
    let path: String
    let receipt: NativeMemoryCitationReceipt
}

extension EnvironmentValues {
    @Entry var memoryCitationOwner: LocalProfileID?
    @Entry var openMemoryCitation: ((NativeMemoryCitationRequest) -> Void)?
}
