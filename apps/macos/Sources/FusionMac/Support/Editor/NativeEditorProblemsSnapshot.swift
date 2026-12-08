import Foundation
import FusionLanguageServiceProtocol

/// A bounded presentation value for one exact diagnostic report. Rows cannot
/// confer file authority and their offsets are never accepted back from views.
struct NativeEditorProblemsSnapshot: Equatable {
    enum State: Equatable { case disabled, starting, checking, ready, paused, stopping, unavailable, unsupported, detached, draft }
    struct Row: Identifiable, Equatable {
        let id: Int
        let message: String
        let severity: FusionLanguageServiceResponse.Severity
        let line: Int
        let column: Int
    }
    let state: State
    var reportID: UUID? = nil
    var rows: [Row] = []
    var truncated = false

    var errorCount: Int { rows.filter { $0.severity == .error }.count }
    var warningCount: Int { rows.filter { $0.severity == .warning }.count }

    init(state: State, reportID: UUID? = nil, rows: [Row] = [], truncated: Bool = false) {
        self.state = state; self.reportID = reportID; self.rows = rows; self.truncated = truncated
    }

    init(report: NativeLanguageServiceDocuments.DiagnosticReport, source: String) {
        // One pass over the text and sorted offsets; CRLF is one line break.
        let units = Array(source.utf16)
        guard report.items.allSatisfy({ $0.range.location >= 0 && $0.range.length >= 0 &&
            $0.range.location <= units.count && $0.range.length <= units.count - $0.range.location }) else {
            self.init(state: .unavailable); return
        }
        let indexed = report.items.enumerated().sorted { $0.element.range.location < $1.element.range.location }
        var positions: [Int: (Int, Int)] = [:]
        var cursor = 0, line = 1, column = 1
        for (index, diagnostic) in indexed {
            let target = diagnostic.range.location
            while cursor < target {
                let unit = units[cursor]
                if unit == 13 && cursor + 1 < units.count && units[cursor + 1] == 10 {
                    column += 1 // The LF still belongs to this CRLF line.
                } else if unit == 13 || unit == 10 || unit == 0x85 || unit == 0x2028 || unit == 0x2029 {
                    line += 1; column = 1
                }
                else if !(0xDC00...0xDFFF).contains(unit) || cursor == 0 || !(0xD800...0xDBFF).contains(units[cursor - 1]) {
                    column += 1
                }
                cursor += 1
            }
            positions[index] = (line, column)
        }
        self.init(state: .ready, reportID: report.id,
                  rows: report.items.enumerated().map { index, item in
                      let position = positions[index] ?? (1, 1)
                      return Row(id: index, message: item.message, severity: item.severity,
                                 line: position.0, column: position.1)
                  }, truncated: report.truncated)
    }
}
