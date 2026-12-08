import Foundation
import FusionCore

extension ProjectRelativePath {
    static func checkpointPath(_ relative: String) throws -> Self {
        try Self(components: relative.split(separator: "/", omittingEmptySubsequences: false).map {
            try ProjectRawName(bytes: Data($0.utf8))
        })
    }

    var checkpointDisplayPath: String { components.map(\.displayName).joined(separator: "/") }
}
