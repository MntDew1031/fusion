import Foundation

enum NativeMemoryGalaxyLimits {
    static let maximumNotes = 10_000
    static let maximumNodes = 32_768
    static let maximumEntries = 250_000
    static let maximumDepth = 64
    static let maximumEdges = 131_072
    static let maximumNoteBytes = 2 * 1_024 * 1_024
    static let maximumReadBytes = 64 * 1_024 * 1_024
    static let maximumInputBytes = 128 * 1_024 * 1_024
    static let maximumOutputBytes = 64 * 1_024 * 1_024
    static let maximumPathBytes = 4_096
    static let deadlineSeconds = 120
}

struct NativeMemoryGalaxyProgress: Sendable, Equatable {
    enum Stage: Sendable, Equatable { case inventory, reading, building }
    let stage: Stage
    let completed: Int
    let total: Int?
}
