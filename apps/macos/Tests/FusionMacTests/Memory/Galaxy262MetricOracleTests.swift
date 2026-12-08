import Foundation
import simd
import XCTest
@testable import FusionMac

final class Galaxy262MetricOracleTests: XCTestCase {
    func testOneSharedCohortUsesHandComputableEdgeAndCentroidMeans() throws {
        let fixture = try makeFixture(groups: 2)
        let report = try Galaxy262MetricOracle.report(result: fixture.result, baseline: fixture.baseline,
            candidate: fixture.candidate, baselineSeconds: 1.25, candidateSeconds: 9.5)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(report.json.utf8)) as? [String: Any])
        XCTAssertEqual(json["eligibleCommunityCountAtLeast10"] as? Int, 2)
        XCTAssertEqual(json["internalUndirectedEdgeCount"] as? Int, 20)
        XCTAssertEqual(json["centroidPairCount"] as? Int, 1)
        XCTAssertEqual(try XCTUnwrap(json["baseline261MeanInternalLinkLength"] as? Double), 2, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(json["baseline261MeanCentroidDistance"] as? Double), 10, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(report.baselineRatio), 0.2, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(json["candidate262MeanInternalLinkLength"] as? Double), 1, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(json["candidate262MeanCentroidDistance"] as? Double), 20, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(report.candidateRatio), 0.05, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(json["relativeRatioReduction"] as? Double), 0.75, accuracy: 0.0001)
        XCTAssertTrue(json["ratioUndefinedReason"] is NSNull)
        for key in ["graphSHA256", "communityMembershipSHA256", "eligibleCommunityIDsSHA256"] {
            XCTAssertEqual((json[key] as? String)?.count, 64)
        }
    }

    func testSingleEligibleCommunityReportsUndefinedRatioExplicitly() throws {
        let fixture = try makeFixture(groups: 1)
        let report = try Galaxy262MetricOracle.report(result: fixture.result, baseline: fixture.baseline,
            candidate: fixture.candidate, baselineSeconds: 1, candidateSeconds: 2)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(report.json.utf8)) as? [String: Any])
        XCTAssertEqual(json["eligibleCommunityCountAtLeast10"] as? Int, 1)
        XCTAssertEqual(json["internalUndirectedEdgeCount"] as? Int, 10)
        XCTAssertEqual(json["centroidPairCount"] as? Int, 0)
        XCTAssertTrue(json["baseline261Ratio"] is NSNull)
        XCTAssertTrue(json["candidate262Ratio"] is NSNull)
        XCTAssertEqual(json["ratioUndefinedReason"] as? String, "fewerThanTwoEligibleCommunities")
    }

    private func makeFixture(groups: Int) throws -> (result: MemoryGalaxyResultV2,
        baseline: Galaxy261BaselineLayout, candidate: NativeMemoryGalaxy3DLayout) {
        let count = groups * 10
        let nodes: [MemoryGalaxyResultV2.Node] = (0..<count).map { index in
            let path = "\(index / 10)-\(index % 10).md"
            return .init(id: "note:\(path)", kind: .note, scope: .vault,
                label: "\(index / 10)-\(index % 10)", path: path,
                parentId: nil, workspaceKey: nil, size: 1, updatedAt: 1,
                referenceCount: 2, parseState: .parsed)
        }
        let pairs = (0..<count).map { index in (index, (index / 10) * 10 + (index + 1) % 10) }
        let edges: [MemoryGalaxyResultV2.Edge] = pairs.map { source, target in
            .init(id: "reference:\(nodes[source].id):\(nodes[target].id)",
                source: nodes[source].id, target: nodes[target].id, kind: .reference)
        }
        let result = MemoryGalaxyResultV2(version: 2, snapshotId: "00000000-0000-4000-8000-000000000262",
            generatedAt: 0, status: .complete,
            parse: .init(eligibleDocuments: count, parsedDocuments: count, parsedUTF8Bytes: count,
                readUTF8Bytes: count, omitted: .init(documentLimit: 0, byteLimit: 0, fileTooLarge: 0, invalidUTF8: 0)),
            inventoryComplete: true, noteCount: count, folderCount: 0, nodes: nodes, edges: edges,
            layout: .markdown)
        try result.validate()
        let ids = nodes.map { Data($0.id.utf8) }
        let degrees = Dictionary(uniqueKeysWithValues: ids.map { ($0, 2) })
        let communities = try NativeMemoryGalaxy3DCommunities(ordered: nodes, ids: ids,
            notes: Array(nodes.indices), references: pairs, degrees: Array(repeating: 2, count: count))
        let baselinePositions = Dictionary(uniqueKeysWithValues: ids.enumerated().map { index, id in
            (id, SIMD3<Float>(Float(index / 10 * 10 + (index % 2 == 0 ? -1 : 1)), 0, 0))
        })
        let candidatePositions = Dictionary(uniqueKeysWithValues: ids.enumerated().map { index, id in
            (id, SIMD3<Float>(Float(index / 10 * 20) + (index % 2 == 0 ? -0.5 : 0.5), 0, 0))
        })
        let baseline = Galaxy261BaselineLayout(positions: baselinePositions, degrees: degrees,
            orderedIDs: ids, referencePairs: pairs)
        let candidate = NativeMemoryGalaxy3DLayout(positions: candidatePositions, degrees: degrees,
            orderedIDs: ids, referencePairs: pairs, communities: communities, tick: 300)
        return (result, baseline, candidate)
    }
}
