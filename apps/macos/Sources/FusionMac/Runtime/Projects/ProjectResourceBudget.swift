import Foundation
import FusionCore

/// One instance is shared by every project service in the application process.
/// Reservations precede work; cancellation does not release a blocked operation.
final class ProjectResourceBudget: @unchecked Sendable {
    enum Resource: String, CaseIterable, Sendable {
        case activeEnumeration, queuedEnumeration, rootScope, cursor, fileDescriptor
        case loadedNode, retainedNameByte, contentPreview, activeContentRead, editorBuffer
        case activeSourceSave, retainedSourceSaveByte, retainedFileAssistanceByte

        var globalLimit: Int {
            switch self {
            case .activeEnumeration: ProjectLimits.maximumActiveEnumerations
            case .queuedEnumeration: ProjectLimits.maximumQueuedEnumerations
            case .rootScope: ProjectLimits.maximumActiveRootScopes
            case .cursor: ProjectLimits.maximumCursors
            case .fileDescriptor: ProjectLimits.maximumFileDescriptors
            case .loadedNode: ProjectLimits.maximumLoadedNodes
            case .retainedNameByte: ProjectLimits.maximumRetainedPayloadBytes
            case .contentPreview: 4
            case .activeContentRead: 2
            case .editorBuffer: 16
            case .retainedFileAssistanceByte: 32 * 1_048_576
            case .activeSourceSave: ProjectLimits.maximumActiveSourceSaves
            case .retainedSourceSaveByte: ProjectLimits.maximumRetainedSourceSaveBytes
            }
        }

        var windowLimit: Int? {
            switch self {
            case .activeEnumeration: ProjectLimits.maximumActiveEnumerationsPerWindow
            case .queuedEnumeration: ProjectLimits.maximumQueuedEnumerationsPerWindow
            case .cursor: ProjectLimits.maximumCursorsPerWindow
            case .loadedNode: ProjectLimits.maximumLoadedNodesPerWindow
            case .contentPreview, .activeContentRead: 1
            case .editorBuffer: 8
            case .retainedFileAssistanceByte: 8 * 1_048_576
            case .activeSourceSave, .retainedSourceSaveByte: nil
            default: nil
            }
        }
    }

    enum Scope: Equatable, Sendable { case process, window }
    enum Failure: Error, Equatable, Sendable {
        case invalidReservation
        case windowRequired(Resource)
        case capacity(Resource, Scope)
    }

    struct Demand: Sendable {
        let resource: Resource
        let amount: Int
        init(_ resource: Resource, _ amount: Int = 1) {
            self.resource = resource
            self.amount = amount
        }
    }

    struct Snapshot: Sendable {
        fileprivate let global: [Resource: Int]
        fileprivate let windows: [UUID: [Resource: Int]]
        let reservations: Int

        func count(_ resource: Resource, windowID: UUID? = nil) -> Int {
            if let windowID { return windows[windowID]?[resource] ?? 0 }
            return global[resource] ?? 0
        }
    }

    /// Neither this token nor a snapshot represents filesystem authority.
    /// Keep the token alive until the actual resource has closed, including
    /// cancellation paths where a kernel call has not returned yet.
    final class Reservation: Sendable {
        private let budget: ProjectResourceBudget
        private let id: UUID

        fileprivate init(budget: ProjectResourceBudget, id: UUID) {
            self.budget = budget
            self.id = id
        }

        func release() { budget.release(id) }

        /// Transfer part of this allocation without reserving again. The child
        /// inherits the same window; this token owns only the remainder.
        func partition(_ demands: [Demand]) throws -> Reservation {
            try budget.partition(id, demands: demands)
        }

        deinit { budget.release(id) }
    }

    private struct Allocation {
        let windowID: UUID?
        let amounts: [Resource: Int]
    }

    private let lock = NSLock()
    private var global: [Resource: Int] = [:]
    private var windows: [UUID: [Resource: Int]] = [:]
    private var allocations: [UUID: Allocation] = [:]

    /// A batch is all-or-nothing, so node and retained-name budgets cannot drift.
    /// Inputs contain only fixed resource names, integer counts and window IDs.
    func reserve(_ demands: [Demand], windowID: UUID? = nil) throws -> Reservation {
        guard !demands.isEmpty, demands.count <= Resource.allCases.count else {
            throw Failure.invalidReservation
        }
        var amounts: [Resource: Int] = [:]
        for demand in demands {
            guard demand.amount > 0 else { throw Failure.invalidReservation }
            let previous = amounts[demand.resource] ?? 0
            guard demand.amount <= demand.resource.globalLimit - previous else {
                throw Failure.capacity(demand.resource, .process)
            }
            if demand.resource.windowLimit != nil, windowID == nil {
                throw Failure.windowRequired(demand.resource)
            }
            amounts[demand.resource] = previous + demand.amount
        }

        lock.lock()
        defer { lock.unlock() }
        // Stable ordering makes capacity errors predictable when several limits
        // are reached together. No counters change before every check succeeds.
        for resource in Resource.allCases {
            guard let amount = amounts[resource] else { continue }
            if amount > resource.globalLimit - (global[resource] ?? 0) {
                throw Failure.capacity(resource, .process)
            }
            if let limit = resource.windowLimit, let windowID,
               amount > limit - (windows[windowID]?[resource] ?? 0) {
                throw Failure.capacity(resource, .window)
            }
        }
        let id = UUID()
        allocations[id] = Allocation(windowID: windowID, amounts: amounts)
        for (resource, amount) in amounts {
            global[resource, default: 0] += amount
            if let windowID { windows[windowID, default: [:]][resource, default: 0] += amount }
        }
        return Reservation(budget: self, id: id)
    }

    func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(global: global, windows: windows, reservations: allocations.count)
    }

    private func partition(_ id: UUID, demands: [Demand]) throws -> Reservation {
        guard !demands.isEmpty, demands.count <= Resource.allCases.count else {
            throw Failure.invalidReservation
        }
        lock.lock()
        defer { lock.unlock() }
        guard let allocation = allocations[id] else { throw Failure.invalidReservation }
        var transferred: [Resource: Int] = [:]
        for demand in demands {
            let available = allocation.amounts[demand.resource] ?? 0
            let selected = transferred[demand.resource] ?? 0
            guard demand.amount > 0, demand.amount <= available - selected else {
                throw Failure.invalidReservation
            }
            transferred[demand.resource] = selected + demand.amount
        }
        var remainder = allocation.amounts
        for (resource, amount) in transferred {
            let remaining = (remainder[resource] ?? 0) - amount
            if remaining == 0 { remainder.removeValue(forKey: resource) }
            else { remainder[resource] = remaining }
        }
        let childID = UUID()
        if remainder.isEmpty { allocations.removeValue(forKey: id) }
        else { allocations[id] = Allocation(windowID: allocation.windowID, amounts: remainder) }
        allocations[childID] = Allocation(windowID: allocation.windowID, amounts: transferred)
        // Global/window counters deliberately remain untouched. Release and
        // competing partitions use this same lock, so ownership cannot revive.
        return Reservation(budget: self, id: childID)
    }

    private func release(_ id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        guard let allocation = allocations.removeValue(forKey: id) else { return }
        for (resource, amount) in allocation.amounts {
            let remaining = (global[resource] ?? 0) - amount
            if remaining == 0 { global.removeValue(forKey: resource) }
            else { global[resource] = remaining }
            if let windowID = allocation.windowID {
                let localRemaining = (windows[windowID]?[resource] ?? 0) - amount
                if localRemaining == 0 { windows[windowID]?.removeValue(forKey: resource) }
                else { windows[windowID]?[resource] = localRemaining }
                if windows[windowID]?.isEmpty == true { windows.removeValue(forKey: windowID) }
            }
        }
    }
}
