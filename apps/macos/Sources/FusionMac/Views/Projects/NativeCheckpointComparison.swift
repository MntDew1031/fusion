import Foundation
import FusionCore
import SwiftUI

struct NativeCheckpointComparison: View {
    let current: String
    let restore: String
    let diff: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Current: \(current)\nRestore: \(restore)")
            if let diff { Text(verbatim: diff) }
        }
        .font(.system(.caption, design: .monospaced))
        .textSelection(.enabled)
    }

    static func textDiff(from oldBytes: Data, to newBytes: Data) -> String? {
        guard oldBytes != newBytes,
              let old = String(data: oldBytes, encoding: .utf8), !oldBytes.contains(0),
              let new = String(data: newBytes, encoding: .utf8), !newBytes.contains(0) else { return nil }
        if oldBytes.count <= 4096, newBytes.count <= 4096,
           let plan = try? NativeAgentMutationHunkPlan(originalText: old, proposedText: new) {
            return plan.hunks.map { hunk in
                "Line \(hunk.originalLines.lowerBound + 1)\n− \(String(decoding: hunk.originalBytes, as: UTF8.self))\n+ \(String(decoding: hunk.proposedBytes, as: UTF8.self))"
            }.joined(separator: "\n")
        }
        let offset = zip(oldBytes, newBytes).prefix(while: { $0.0 == $0.1 }).count
        let removed = String(decoding: oldBytes.dropFirst(offset).prefix(1024), as: UTF8.self)
        let inserted = String(decoding: newBytes.dropFirst(offset).prefix(1024), as: UTF8.self)
        return "Preview at byte \(offset) (up to 1 KiB per side)\n− \(removed)\n+ \(inserted)"
    }
}
