import CryptoKit
import Foundation
import simd
@testable import FusionMac

/// One immutable result and one community cohort are shared by both frozen solvers.
enum Galaxy262MetricOracle {
    struct Report: Sendable {
        let json: String
        let baselineRatio: Double?
        let candidateRatio: Double?
    }

    enum Failure: Error { case mismatchedGraph, missingPosition }

    static func report(result: MemoryGalaxyResultV2, baseline: Galaxy261BaselineLayout,
        candidate: NativeMemoryGalaxy3DLayout, baselineSeconds: Double, candidateSeconds: Double) throws -> Report {
        guard baseline.orderedIDs == candidate.orderedIDs,
              baseline.positions.count == result.nodes.count,
              candidate.positions.count == result.nodes.count else { throw Failure.mismatchedGraph }
        let eligible = candidate.communities.groups.filter { $0.count >= 10 }
        let eligibleIDs = Set(eligible.map(\.id))
        let internalPairs = candidate.referencePairs.filter { a, b in
            let source = candidate.orderedIDs[a], target = candidate.orderedIDs[b]
            guard let group = candidate.communities.membership[source] else { return false }
            return eligibleIDs.contains(group) && candidate.communities.membership[target] == group
        }
        let pairCount = eligible.count * (eligible.count - 1) / 2
        func spatial(_ positions: [Data: SIMD3<Float>]) throws -> (Double?, Double?, Double?) {
            let links = try internalPairs.map { a, b -> Double in
                guard let first = positions[candidate.orderedIDs[a]],
                      let second = positions[candidate.orderedIDs[b]] else { throw Failure.missingPosition }
                return Double(simd_length(first - second))
            }
            let centroids = try eligible.map { group -> SIMD3<Double> in
                let points = try group.memberIDs.map { id -> SIMD3<Double> in
                    guard let point = positions[id] else { throw Failure.missingPosition }
                    return SIMD3<Double>(Double(point.x), Double(point.y), Double(point.z))
                }
                return points.reduce(.zero, +) / Double(points.count)
            }
            var distances = [Double]()
            for first in centroids.indices {
                for second in (first + 1)..<centroids.count {
                    distances.append(simd_length(centroids[first] - centroids[second]))
                }
            }
            let meanLink = links.isEmpty ? nil : links.reduce(0, +) / Double(links.count)
            let meanCentroid = distances.isEmpty ? nil : distances.reduce(0, +) / Double(distances.count)
            let ratio = meanLink.flatMap { numerator in meanCentroid.flatMap { $0 > 0 ? numerator / $0 : nil } }
            return (meanLink, meanCentroid, ratio)
        }
        let old = try spatial(baseline.positions), new = try spatial(candidate.positions)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let graphDigest = digest(try encoder.encode(result))
        let membership = candidate.communities.membership.keys.sorted { $0.lexicographicallyPrecedes($1) }
            .map { "\(hex($0)):\(hex(candidate.communities.membership[$0]!))" }.joined(separator: "\n")
        let eligibleDigest = eligible.map { hex($0.id) }.joined(separator: "\n")
        let reduction = (old.2 != nil && new.2 != nil && old.2! > 0)
            ? (old.2! - new.2!) / old.2! : nil
        let reason: String? = internalPairs.isEmpty ? "noEligibleInternalEdges" :
            pairCount == 0 ? "fewerThanTwoEligibleCommunities" :
            old.1 == 0 || new.1 == 0 ? "zeroCentroidDistance" : nil
        let payload: [String: Any] = [
            "graphSHA256": graphDigest,
            "communityMembershipSHA256": digest(Data(membership.utf8)),
            "eligibleCommunityIDsSHA256": digest(Data(eligibleDigest.utf8)),
            "eligibleCommunityCountAtLeast10": eligible.count,
            "internalUndirectedEdgeCount": internalPairs.count,
            "centroidPairCount": pairCount,
            "notes": result.noteCount,
            "folders": result.folderCount,
            "baseline261LayoutSeconds": baselineSeconds,
            "candidate262FinalOnlyLayoutSeconds": candidateSeconds,
            "baseline261MeanInternalLinkLength": jsonNumber(old.0),
            "baseline261MeanCentroidDistance": jsonNumber(old.1),
            "baseline261Ratio": jsonNumber(old.2),
            "candidate262MeanInternalLinkLength": jsonNumber(new.0),
            "candidate262MeanCentroidDistance": jsonNumber(new.1),
            "candidate262Ratio": jsonNumber(new.2),
            "relativeRatioReduction": jsonNumber(reduction),
            "ratioUndefinedReason": reason.map { $0 as Any } ?? NSNull()
        ]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]), as: UTF8.self)
        return Report(json: json, baselineRatio: old.2, candidateRatio: new.2)
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
    private static func hex(_ bytes: Data) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
    private static func jsonNumber(_ value: Double?) -> Any { value.map { $0 as Any } ?? NSNull() }
}
