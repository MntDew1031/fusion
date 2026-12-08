import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class ProjectResourceBudgetTests: XCTestCase {
    func testEveryProcessCeilingIsEnforcedAcrossWindows() throws {
        for resource in ProjectResourceBudget.Resource.allCases {
            let budget = ProjectResourceBudget()
            let localLimit = resource.windowLimit ?? resource.globalLimit
            var tokens: [ProjectResourceBudget.Reservation] = []
            var remaining = resource.globalLimit
            while remaining > 0 {
                let amount = min(localLimit, remaining)
                tokens.append(try budget.reserve([.init(resource, amount)], windowID: UUID()))
                remaining -= amount
            }
            XCTAssertEqual(budget.snapshot().count(resource), resource.globalLimit)
            XCTAssertThrowsError(try budget.reserve([.init(resource)], windowID: UUID())) {
                XCTAssertEqual($0 as? ProjectResourceBudget.Failure, .capacity(resource, .process))
            }
            tokens.forEach { $0.release() }
            XCTAssertEqual(budget.snapshot().count(resource), 0)
            XCTAssertEqual(budget.snapshot().reservations, 0)
        }
    }

    func testWindowCeilingsAreIndependentButNotOptional() throws {
        for resource in ProjectResourceBudget.Resource.allCases where resource.windowLimit != nil {
            let budget = ProjectResourceBudget()
            let window = UUID()
            XCTAssertThrowsError(try budget.reserve([.init(resource)])) {
                XCTAssertEqual($0 as? ProjectResourceBudget.Failure, .windowRequired(resource))
            }
            let first = try budget.reserve([.init(resource, resource.windowLimit!)], windowID: window)
            XCTAssertThrowsError(try budget.reserve([.init(resource)], windowID: window)) {
                XCTAssertEqual($0 as? ProjectResourceBudget.Failure, .capacity(resource, .window))
            }
            let second = try budget.reserve([.init(resource)], windowID: UUID())
            second.release()
            first.release()
            XCTAssertEqual(budget.snapshot().count(resource, windowID: window), 0)
        }
    }

    func testFailedBatchDoesNotPartiallyChargeNodesOrBytes() throws {
        let budget = ProjectResourceBudget()
        let window = UUID()
        let full = try budget.reserve([.init(.retainedNameByte, 64 * 1024 * 1024)])
        XCTAssertThrowsError(try budget.reserve([.init(.loadedNode, 10), .init(.retainedNameByte, 50)], windowID: window))
        XCTAssertEqual(budget.snapshot().count(.loadedNode), 0)
        XCTAssertEqual(budget.snapshot().count(.loadedNode, windowID: window), 0)
        XCTAssertEqual(budget.snapshot().reservations, 1)
        full.release()
        let accepted = try budget.reserve([.init(.loadedNode, 10), .init(.retainedNameByte, 50)], windowID: window)
        XCTAssertEqual(budget.snapshot().count(.loadedNode), 10)
        XCTAssertEqual(budget.snapshot().count(.retainedNameByte), 50)
        accepted.release()
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testDuplicateDemandsAggregateAndMalformedAmountsNeverMutate() throws {
        let budget = ProjectResourceBudget()
        for amount in [0, -1, Int.min, Int.max] {
            XCTAssertThrowsError(try budget.reserve([.init(.fileDescriptor, amount)]))
            XCTAssertEqual(budget.snapshot().reservations, 0)
        }
        XCTAssertThrowsError(try budget.reserve([]))
        XCTAssertThrowsError(try budget.reserve(Array(repeating: .init(.fileDescriptor), count: ProjectResourceBudget.Resource.allCases.count + 1)))
        XCTAssertThrowsError(try budget.reserve([.init(.fileDescriptor, 96), .init(.fileDescriptor, Int.max)]))
        let token = try budget.reserve([.init(.fileDescriptor, 10), .init(.fileDescriptor, 20)])
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 30)
        token.release()
        token.release()
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
    }

    func testDroppingReservationReleasesExactlyOnce() throws {
        let budget = ProjectResourceBudget()
        var token: ProjectResourceBudget.Reservation? = try budget.reserve([.init(.rootScope)])
        XCTAssertNotNil(token)
        XCTAssertEqual(budget.snapshot().count(.rootScope), 1)
        token = nil
        XCTAssertEqual(budget.snapshot().count(.rootScope), 0)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testConcurrentReservationsNeverExceedGlobalCapacity() async {
        let budget = ProjectResourceBudget()
        let successes = await withTaskGroup(of: ProjectResourceBudget.Reservation?.self) { group in
            for _ in 0..<200 {
                group.addTask { try? budget.reserve([.init(.fileDescriptor)]) }
            }
            var tokens: [ProjectResourceBudget.Reservation] = []
            for await token in group { if let token { tokens.append(token) } }
            return tokens
        }
        XCTAssertEqual(successes.count, 96)
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 96)
        await withTaskGroup(of: Void.self) { group in
            for token in successes {
                group.addTask { token.release() }
                group.addTask { token.release() }
            }
        }
        XCTAssertEqual(budget.snapshot().reservations, 0)
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
    }

    func testCancellationDoesNotReleaseWorkWhichStillOwnsItsReservation() async throws {
        let budget = ProjectResourceBudget()
        let window = UUID()
        let token = try budget.reserve([.init(.activeEnumeration), .init(.fileDescriptor)], windowID: window)
        let operation = Task { try? await Task.sleep(for: .seconds(30)) }
        operation.cancel()
        await operation.value
        XCTAssertEqual(budget.snapshot().count(.activeEnumeration), 1)
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 1)
        token.release() // Owner closes the actual resource before releasing.
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testSourceSaveEnvelopeIsExactAndProcessWide() throws {
        let budget = ProjectResourceBudget()
        let held = try budget.reserve([
            .init(.activeSourceSave),
            .init(.retainedSourceSaveByte, ProjectLimits.maximumRetainedSourceSaveBytes),
        ])
        XCTAssertEqual(ProjectLimits.maximumActiveSourceSaves, 1)
        XCTAssertEqual(ProjectLimits.maximumRetainedSourceSaveBytes, 3_571_712)
        XCTAssertEqual(budget.snapshot().count(.activeSourceSave), 1)
        XCTAssertEqual(budget.snapshot().count(.retainedSourceSaveByte), 3_571_712)
        XCTAssertThrowsError(try budget.reserve([.init(.activeSourceSave)])) {
            XCTAssertEqual($0 as? ProjectResourceBudget.Failure, .capacity(.activeSourceSave, .process))
        }
        held.release()
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testPartitionKeepsExactSourceSaveCountersForEmptyAndMaximumProposal() throws {
        for proposalCount in [0, 1_048_576] {
            let budget = ProjectResourceBudget()
            let parent = try budget.reserve([
                .init(.activeSourceSave),
                .init(.retainedSourceSaveByte, ProjectLimits.maximumRetainedSourceSaveBytes),
            ])
            var transfer: [ProjectResourceBudget.Demand] = [.init(.activeSourceSave)]
            if proposalCount > 0 { transfer.append(.init(.retainedSourceSaveByte, proposalCount)) }
            let child = try parent.partition(transfer)
            XCTAssertEqual(budget.snapshot().count(.activeSourceSave), 1)
            XCTAssertEqual(budget.snapshot().count(.retainedSourceSaveByte), 3_571_712)
            XCTAssertEqual(budget.snapshot().reservations, 2)
            parent.release()
            parent.release()
            XCTAssertEqual(budget.snapshot().count(.activeSourceSave), 1)
            XCTAssertEqual(budget.snapshot().count(.retainedSourceSaveByte), proposalCount)
            XCTAssertEqual(budget.snapshot().reservations, 1)
            XCTAssertThrowsError(try budget.reserve([.init(.activeSourceSave)]))
            child.release()
            child.release()
            XCTAssertEqual(budget.snapshot().count(.activeSourceSave), 0)
            XCTAssertEqual(budget.snapshot().count(.retainedSourceSaveByte), 0)
            XCTAssertEqual(budget.snapshot().reservations, 0)
            let next = try budget.reserve([
                .init(.activeSourceSave),
                .init(.retainedSourceSaveByte, 3_571_712),
            ])
            next.release()
        }
    }

    func testPartitionPreservesWindowAccountingAndReleasesOnlyEachOwnedPart() throws {
        let budget = ProjectResourceBudget()
        let window = UUID()
        let parent = try budget.reserve([
            .init(.loadedNode, 10), .init(.retainedNameByte, 100),
        ], windowID: window)
        let child = try parent.partition([
            .init(.loadedNode, 2), .init(.loadedNode, 3), .init(.retainedNameByte, 40),
        ])
        for scope in [nil, window] {
            XCTAssertEqual(budget.snapshot().count(.loadedNode, windowID: scope), 10)
            XCTAssertEqual(budget.snapshot().count(.retainedNameByte, windowID: scope), 100)
        }
        child.release()
        for scope in [nil, window] {
            XCTAssertEqual(budget.snapshot().count(.loadedNode, windowID: scope), 5)
            XCTAssertEqual(budget.snapshot().count(.retainedNameByte, windowID: scope), 60)
        }
        parent.release()
        XCTAssertEqual(budget.snapshot().count(.loadedNode, windowID: window), 0)
        XCTAssertEqual(budget.snapshot().count(.retainedNameByte, windowID: window), 0)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testInvalidOrExcessPartitionIsAtomicAndCannotUseAnotherAllocation() throws {
        let budget = ProjectResourceBudget()
        let parent = try budget.reserve([.init(.fileDescriptor, 10)])
        let unrelated = try budget.reserve([.init(.rootScope), .init(.fileDescriptor, 5)])
        let invalid: [[ProjectResourceBudget.Demand]] = [
            [], [.init(.fileDescriptor, 0)], [.init(.fileDescriptor, -1)],
            [.init(.fileDescriptor, Int.min)], [.init(.fileDescriptor, Int.max)],
            [.init(.fileDescriptor, 11)], [.init(.rootScope)],
            [.init(.fileDescriptor, 6), .init(.fileDescriptor, 5)],
            [.init(.fileDescriptor, 1), .init(.rootScope)],
            [.init(.fileDescriptor, 1), .init(.fileDescriptor, Int.max)],
            Array(repeating: .init(.fileDescriptor), count: ProjectResourceBudget.Resource.allCases.count + 1),
        ]
        for demands in invalid {
            XCTAssertThrowsError(try parent.partition(demands)) {
                XCTAssertEqual($0 as? ProjectResourceBudget.Failure, .invalidReservation)
            }
            XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 15)
            XCTAssertEqual(budget.snapshot().count(.rootScope), 1)
            XCTAssertEqual(budget.snapshot().reservations, 2)
        }
        parent.release()
        unrelated.release()
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testWholePartitionRetiresParentAndRejectsReleasedOrReplayedTransfer() throws {
        let budget = ProjectResourceBudget()
        let parent = try budget.reserve([.init(.activeSourceSave)])
        let child = try parent.partition([.init(.activeSourceSave)])
        XCTAssertEqual(budget.snapshot().reservations, 1)
        XCTAssertThrowsError(try parent.partition([.init(.activeSourceSave)]))
        parent.release()
        XCTAssertEqual(budget.snapshot().count(.activeSourceSave), 1)
        child.release()
        XCTAssertThrowsError(try child.partition([.init(.activeSourceSave)]))
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testDroppingPartitionAndParentReleasesOnlyTheirRemainingOwnership() throws {
        let budget = ProjectResourceBudget()
        var parent: ProjectResourceBudget.Reservation? = try budget.reserve([
            .init(.activeSourceSave), .init(.retainedSourceSaveByte, 3_571_712),
        ])
        var child = try parent?.partition([
            .init(.activeSourceSave), .init(.retainedSourceSaveByte, 1_048_576),
        ])
        XCTAssertNotNil(child)
        parent = nil
        XCTAssertEqual(budget.snapshot().count(.retainedSourceSaveByte), 1_048_576)
        XCTAssertEqual(budget.snapshot().count(.activeSourceSave), 1)
        child = nil
        XCTAssertEqual(budget.snapshot().count(.retainedSourceSaveByte), 0)
        XCTAssertEqual(budget.snapshot().count(.activeSourceSave), 0)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testConcurrentWholePartitionsTransferExactlyOnce() async throws {
        let budget = ProjectResourceBudget()
        let parent = try budget.reserve([.init(.activeSourceSave)])
        let children = await withTaskGroup(of: ProjectResourceBudget.Reservation?.self) { group in
            for _ in 0..<100 {
                group.addTask { try? parent.partition([.init(.activeSourceSave)]) }
            }
            var held: [ProjectResourceBudget.Reservation] = []
            for await child in group { if let child { held.append(child) } }
            return held
        }
        XCTAssertEqual(children.count, 1)
        XCTAssertEqual(budget.snapshot().count(.activeSourceSave), 1)
        XCTAssertEqual(budget.snapshot().reservations, 1)
        parent.release()
        children.forEach { $0.release() }
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testPartitionRacingParentReleaseNeverResurrectsOrRefundsChildOwnership() async throws {
        for _ in 0..<100 {
            let budget = ProjectResourceBudget()
            let parent = try budget.reserve([
                .init(.activeSourceSave), .init(.retainedSourceSaveByte, 3_571_712),
            ])
            let child = await withTaskGroup(of: ProjectResourceBudget.Reservation?.self) { group in
                group.addTask { parent.release(); return nil }
                group.addTask {
                    try? parent.partition([
                        .init(.activeSourceSave), .init(.retainedSourceSaveByte, 1_048_576),
                    ])
                }
                var held: ProjectResourceBudget.Reservation?
                for await value in group { if let value { held = value } }
                return held
            }
            XCTAssertEqual(budget.snapshot().count(.activeSourceSave), child == nil ? 0 : 1)
            XCTAssertEqual(budget.snapshot().count(.retainedSourceSaveByte), child == nil ? 0 : 1_048_576)
            XCTAssertEqual(budget.snapshot().reservations, child == nil ? 0 : 1)
            parent.release()
            child?.release()
            XCTAssertEqual(budget.snapshot().count(.activeSourceSave), 0)
            XCTAssertEqual(budget.snapshot().count(.retainedSourceSaveByte), 0)
            XCTAssertEqual(budget.snapshot().reservations, 0)
        }
    }
}
