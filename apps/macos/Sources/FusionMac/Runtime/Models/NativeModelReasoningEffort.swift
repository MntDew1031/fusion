import Foundation

struct NativeModelReasoningEffort: Equatable, Sendable {
    let effort: String
    let description: String
    var wireID: Data { Data(effort.utf8) }

    static func isValid(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 && !value.unicodeScalars.contains {
            CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
        }
    }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.effort.utf8.elementsEqual(rhs.effort.utf8) && lhs.description.utf8.elementsEqual(rhs.description.utf8)
    }
}
