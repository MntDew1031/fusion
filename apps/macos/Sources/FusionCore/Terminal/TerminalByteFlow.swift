import Foundation

public struct TerminalSessionIdentity: Equatable, Hashable, Sendable {
    public let session: UUID
    public let generation: UUID
    public init(session: UUID = UUID(), generation: UUID = UUID()) {
        self.session = session; self.generation = generation
    }
}

/// One canonical value owned by a serialized native terminal session. No I/O,
/// tasks, closures, text decoding or implicit retry. Copying this value does not
/// establish a second authorized session owner.
public struct TerminalByteFlow: Sendable {
    public struct Limits: Equatable, Sendable {
        public let inputCapacityBytes: Int
        public let maximumInputBytesPerAppend: Int
        public let outputCapacityBytes: Int
        public let outputLowWaterBytes: Int
        public let maximumOutputBatchBytes: Int
        public static let production = Limits(inputCapacityBytes: 256 * 1024,
            maximumInputBytesPerAppend: 64 * 1024, outputCapacityBytes: 4 * 1024 * 1024,
            outputLowWaterBytes: 1024 * 1024, maximumOutputBatchBytes: 64 * 1024)
        /// Smaller limits support deterministic tests. The flow rejects limits
        /// above production ceilings or internally inconsistent watermarks.
        public init(inputCapacityBytes: Int, maximumInputBytesPerAppend: Int,
                    outputCapacityBytes: Int, outputLowWaterBytes: Int,
                    maximumOutputBatchBytes: Int) {
            self.inputCapacityBytes = inputCapacityBytes
            self.maximumInputBytesPerAppend = maximumInputBytesPerAppend
            self.outputCapacityBytes = outputCapacityBytes
            self.outputLowWaterBytes = outputLowWaterBytes
            self.maximumOutputBatchBytes = maximumOutputBatchBytes
        }
    }
    public enum Rejection: Error, Equatable, Sendable {
        case invalidLimits, foreignIdentity, inputFrozen, invalidCount
        case inputChunkTooLarge, inputCapacity, outputCapacity
        case noInputPeek, noOutputBatch, outputSequence, outputSequenceExhausted
    }
    public struct OutputBatch: Equatable, Sendable {
        public let identity: TerminalSessionIdentity
        public let sequence: UInt64
        public let bytes: Data
    }

    public let identity: TerminalSessionIdentity
    public let limits: Limits
    public private(set) var isInputFrozen = false
    public var pendingInputBytes: Int { input.count }
    public var pendingOutputBytes: Int { output.count }
    public var remainingOutputCapacityBytes: Int { limits.outputCapacityBytes - output.count }
    /// Once high water is reached, pause persists until acknowledged bytes bring
    /// pending output to low water or below. Overflow can never reopen admission.
    public var isOutputPaused: Bool { outputPaused || isOutputSequenceExhausted }
    public var isOutputSequenceExhausted: Bool { nextOutputSequence == UInt64.max }
    private var input: ByteRing
    private var output: ByteRing
    private var inputPeekCount: Int?
    private var outputPeekCount: Int?
    private var nextOutputSequence: UInt64
    private var outputPaused = false

    public init(identity: TerminalSessionIdentity, limits: Limits = .production) throws {
        try self.init(identity: identity, limits: limits, initialOutputSequence: 0)
    }
    // Internal boundary seam for tests; production always starts at sequence0.
    init(identity: TerminalSessionIdentity, limits: Limits, initialOutputSequence: UInt64) throws {
        let maximum = Limits.production
        guard limits.inputCapacityBytes > 0, limits.inputCapacityBytes <= maximum.inputCapacityBytes,
              limits.maximumInputBytesPerAppend > 0,
              limits.maximumInputBytesPerAppend <= min(limits.inputCapacityBytes, maximum.maximumInputBytesPerAppend),
              limits.outputCapacityBytes > 0, limits.outputCapacityBytes <= maximum.outputCapacityBytes,
              limits.outputLowWaterBytes >= 0,
              limits.outputLowWaterBytes < limits.outputCapacityBytes,
              limits.outputLowWaterBytes <= maximum.outputLowWaterBytes,
              limits.maximumOutputBatchBytes > 0,
              limits.maximumOutputBatchBytes <= min(limits.outputCapacityBytes, maximum.maximumOutputBatchBytes)
        else { throw Rejection.invalidLimits }
        self.identity = identity; self.limits = limits; nextOutputSequence = initialOutputSequence
        input = ByteRing(capacity: limits.inputCapacityBytes)
        output = ByteRing(capacity: limits.outputCapacityBytes)
    }

    public mutating func appendInput(_ bytes: Data, identity: TerminalSessionIdentity) throws {
        try admitInput(identity)
        guard bytes.count <= limits.maximumInputBytesPerAppend else { throw Rejection.inputChunkTooLarge }
        guard bytes.count <= limits.inputCapacityBytes - input.count else { throw Rejection.inputCapacity }
        input.append(bytes)
    }
    /// A peek does not consume. After each partial write, consume only the actual
    /// written count, then peek again. Returned bytes never exceed64KiB.
    public mutating func peekInput(maximumBytes: Int, identity: TerminalSessionIdentity) throws -> Data? {
        try admitInput(identity)
        guard maximumBytes > 0 else { throw Rejection.invalidCount }
        guard input.count > 0 else { return nil }
        let count = min(maximumBytes, min(limits.maximumInputBytesPerAppend, input.count))
        inputPeekCount = count
        return input.prefix(count)
    }
    public mutating func consumeInput(writtenBytes: Int, identity: TerminalSessionIdentity) throws {
        try admitInput(identity)
        guard let peeked = inputPeekCount else { throw Rejection.noInputPeek }
        guard writtenBytes >= 0, writtenBytes <= peeked else { throw Rejection.invalidCount }
        guard writtenBytes > 0 else { return }
        input.removeFirst(writtenBytes)
        inputPeekCount = nil
    }
    /// Irreversible stop admission: discard unsent input and invalidate any
    /// outstanding peek. Output remains available to the independent drain path.
    public mutating func freezeInput(identity: TerminalSessionIdentity) throws {
        try admitIdentity(identity)
        isInputFrozen = true; input.clear(); inputPeekCount = nil
    }

    /// All-or-nothing admission. The caller must size PTY reads to remaining
    /// capacity and honor isOutputPaused; already-read bytes may fill free space.
    /// Rejected append never changes bytes, pressure state or pending batch.
    public mutating func appendOutput(_ bytes: Data, identity: TerminalSessionIdentity) throws {
        try admitIdentity(identity)
        guard !isOutputSequenceExhausted else { throw Rejection.outputSequenceExhausted }
        guard bytes.count <= remainingOutputCapacityBytes else { throw Rejection.outputCapacity }
        output.append(bytes)
        if output.count == limits.outputCapacityBytes { outputPaused = true }
    }
    /// Repeated peeks return the exact same prefix/sequence until acknowledged,
    /// even if a producer appends more bytes. Transport retains its returned Data.
    public mutating func peekOutput(identity: TerminalSessionIdentity) throws -> OutputBatch? {
        try admitIdentity(identity)
        guard !isOutputSequenceExhausted else { throw Rejection.outputSequenceExhausted }
        guard output.count > 0 else { return nil }
        let count = outputPeekCount ?? min(output.count, limits.maximumOutputBatchBytes)
        outputPeekCount = count
        return OutputBatch(identity: self.identity, sequence: nextOutputSequence, bytes: output.prefix(count))
    }
    public mutating func acknowledgeOutput(identity: TerminalSessionIdentity, sequence: UInt64) throws {
        try admitIdentity(identity)
        guard let count = outputPeekCount else { throw Rejection.noOutputBatch }
        guard sequence == nextOutputSequence else { throw Rejection.outputSequence }
        // peekOutput never offers UInt64.max; no wrapping arithmetic is used.
        guard nextOutputSequence < UInt64.max else { throw Rejection.outputSequenceExhausted }
        output.removeFirst(count); outputPeekCount = nil; nextOutputSequence += 1
        if outputPaused && output.count <= limits.outputLowWaterBytes { outputPaused = false }
    }
    private func admitIdentity(_ supplied: TerminalSessionIdentity) throws {
        guard supplied == identity else { throw Rejection.foreignIdentity }
    }
    private func admitInput(_ supplied: TerminalSessionIdentity) throws {
        try admitIdentity(supplied)
        guard !isInputFrozen else { throw Rejection.inputFrozen }
    }
}

/// Fixed backing arrays bound fragmentation independent of append count. Default
/// rings allocate256KiB+4MiB, plus Array metadata; no per-fragment objects persist.
/// Peeks copy <=64KiB into caller-owned Data. A consumer must not retain unbounded
/// snapshots/peeks; those copies are outside this value's fixed storage budget.
private struct ByteRing: Sendable {
    private var storage: [UInt8]
    private var head = 0
    private(set) var count = 0
    init(capacity: Int) { storage = [UInt8](repeating: 0, count: capacity) }
    mutating func append(_ bytes: Data) {
        guard !bytes.isEmpty else { return }
        precondition(bytes.count <= storage.count - count)
        let tail = (head + count) % storage.count
        let first = min(bytes.count, storage.count - tail)
        storage.withUnsafeMutableBytes { destination in
            bytes.withUnsafeBytes { source in
                destination.baseAddress!.advanced(by: tail).copyMemory(from: source.baseAddress!, byteCount: first)
                if first < bytes.count {
                    destination.baseAddress!.copyMemory(from: source.baseAddress!.advanced(by: first), byteCount: bytes.count - first)
                }
            }
        }
        count += bytes.count
    }
    func prefix(_ requested: Int) -> Data {
        precondition(requested > 0 && requested <= count)
        let first = min(requested, storage.count - head)
        var result = Data(count: requested)
        result.withUnsafeMutableBytes { destination in
            storage.withUnsafeBytes { source in
                destination.baseAddress!.copyMemory(from: source.baseAddress!.advanced(by: head), byteCount: first)
                if first < requested {
                    destination.baseAddress!.advanced(by: first).copyMemory(from: source.baseAddress!, byteCount: requested - first)
                }
            }
        }
        return result
    }
    mutating func removeFirst(_ removed: Int) {
        precondition(removed >= 0 && removed <= count)
        head = (head + removed) % storage.count; count -= removed
    }
    mutating func clear() { head = 0; count = 0 }
}
