import Darwin
import Foundation

/// Allocated before fallible spawn setup. Child-side handles, duplicated spawn
/// descriptors and parent I/O endpoints have distinct, single close owners.
final class NativeCodexChildResources: @unchecked Sendable {
    let input = Pipe()
    let output = Pipe()
    let spawnDescriptors: NativeRuntimeSpawnDescriptorOwner
    private(set) var io: NativeRuntimePipeIO?
    private let lifetime: (any Sendable)?
    private let lock = NSLock()
    private var closes: [Int: NativeRuntimeCleanupState] = [:]

    init(lifetime: (any Sendable)?, closeSpawnDescriptor: @escaping @Sendable (Int32) -> Int32) {
        self.lifetime = lifetime
        spawnDescriptors = NativeRuntimeSpawnDescriptorOwner(closeDescriptor: closeSpawnDescriptor)
    }
    func configureIO() throws {
        guard io == nil else { throw NativeCodexTransportError.launchFailed }
        do {
            io = try NativeRuntimePipeIO(readHandle: output.fileHandleForReading,
                                        writeHandle: input.fileHandleForWriting, writeTimeout: .seconds(1))
        } catch { throw NativeCodexTransportError.launchFailed }
    }
    private func close(_ handle: FileHandle, side: Int) {
        lock.withLock {
            guard closes[side] == nil else { return }
            closes[side] = .ownershipUnknown
            do { try handle.close(); closes[side] = .settled } catch {}
        }
    }
    func closeChildSides() {
        close(input.fileHandleForReading, side: 0)
        close(output.fileHandleForWriting, side: 1)
    }
    func closeParentAfterIOJoined() {
        if let io { io.closeWrite(); io.closeReadAfterReaderExit() }
        else {
            close(input.fileHandleForWriting, side: 2)
            close(output.fileHandleForReading, side: 3)
        }
    }
    func closeUnspawned() {
        spawnDescriptors.closeAll(); closeChildSides(); closeParentAfterIOJoined()
    }
    var cleanupState: NativeRuntimeCleanupState {
        let childSides = lock.withLock { [closes[0] ?? .pending, closes[1] ?? .pending] }
        let parent = io?.cleanupState ?? lock.withLock {
            let values = [closes[2] ?? .pending, closes[3] ?? .pending]
            return values.contains(.ownershipUnknown) ? NativeRuntimeCleanupState.ownershipUnknown :
                (values.allSatisfy { $0 == .settled } ? .settled : .pending)
        }
        let states = childSides + [parent, spawnDescriptors.state]
        if states.contains(.ownershipUnknown) { return .ownershipUnknown }
        return states.allSatisfy { $0 == .settled } ? .settled : .pending
    }
    /// An uncertain close must not lose its retained handle/lifetime on a throw
    /// or destruction path. No retry may target the old descriptor number.
    func retainUncertainCleanup() {
        guard cleanupState != .settled else { return }
        let owner = NativeRuntimeCleanupOwner()
        owner.begin(tasks: [], finalObservation: { [self] in cleanupState })
    }
}
