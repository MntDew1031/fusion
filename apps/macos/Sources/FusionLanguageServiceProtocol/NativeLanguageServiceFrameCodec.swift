import Foundation

/// Bounded, in-memory framing for the local language-service transport.
///
/// Frames are a four-byte unsigned big-endian payload length followed by opaque
/// payload bytes. This deliberately has no JSON or protocol-level semantics.
public struct NativeLanguageServiceFrameCodec {
    public static let maximumPayloadBytes = 16 * 1024 * 1024
    public static let maximumInputChunkBytes = 64 * 1024
    public static let maximumFramesPerAppend = 32

    public enum Failure: Swift.Error, Equatable {
        case emptyPayload
        case payloadTooLarge
        case inputChunkTooLarge
        case invalidFrameLength
        case frameLimitExceeded
        case truncatedFrame
        case finished
    }

    public let maximumPayloadBytes: Int

    private var headerBytes: [UInt8] = []
    private var expectedPayloadLength: Int?
    private var partialPayload = Data()
    private var terminalFailure: Failure?
    private var didFinish = false

    public init?(maximumPayloadBytes: Int = NativeLanguageServiceFrameCodec.maximumPayloadBytes) {
        guard maximumPayloadBytes > 0,
              maximumPayloadBytes <= Self.maximumPayloadBytes else {
            return nil
        }
        self.maximumPayloadBytes = maximumPayloadBytes
    }

    public func encode(_ payload: Data) throws -> Data {
        guard !payload.isEmpty else {
            throw Failure.emptyPayload
        }
        guard payload.count <= maximumPayloadBytes else {
            throw Failure.payloadTooLarge
        }

        let length = UInt32(payload.count)
        var frame = Data(capacity: 4 + payload.count)
        frame.append(UInt8((length >> 24) & 0xFF))
        frame.append(UInt8((length >> 16) & 0xFF))
        frame.append(UInt8((length >> 8) & 0xFF))
        frame.append(UInt8(length & 0xFF))
        frame.append(contentsOf: payload)
        return frame
    }

    public mutating func append(_ input: Data) throws -> [Data] {
        if let terminalFailure {
            throw terminalFailure
        }
        guard !didFinish else {
            throw Failure.finished
        }
        guard input.count <= Self.maximumInputChunkBytes else {
            record(.inputChunkTooLarge)
            throw Failure.inputChunkTooLarge
        }

        var frames: [Data] = []
        var cursor = input.startIndex
        while cursor < input.endIndex {
            if expectedPayloadLength == nil {
                let bytesNeeded = 4 - headerBytes.count
                let bytesAvailable = input.distance(from: cursor, to: input.endIndex)
                let byteCount = min(bytesNeeded, bytesAvailable)
                let nextCursor = input.index(cursor, offsetBy: byteCount)
                headerBytes.append(contentsOf: input[cursor..<nextCursor])
                cursor = nextCursor

                guard headerBytes.count == 4 else {
                    continue
                }

                let length = frameLength(from: headerBytes)
                headerBytes.removeAll(keepingCapacity: true)
                guard length > 0 else {
                    record(.invalidFrameLength)
                    throw Failure.invalidFrameLength
                }
                guard length <= maximumPayloadBytes else {
                    record(.payloadTooLarge)
                    throw Failure.payloadTooLarge
                }
                expectedPayloadLength = length
                partialPayload.reserveCapacity(length)
            }

            guard let expectedPayloadLength else {
                continue
            }
            let bytesNeeded = expectedPayloadLength - partialPayload.count
            let bytesAvailable = input.distance(from: cursor, to: input.endIndex)
            let byteCount = min(bytesNeeded, bytesAvailable)
            let nextCursor = input.index(cursor, offsetBy: byteCount)
            partialPayload.append(contentsOf: input[cursor..<nextCursor])
            cursor = nextCursor

            guard partialPayload.count == expectedPayloadLength else {
                continue
            }
            if frames.count == Self.maximumFramesPerAppend {
                record(.frameLimitExceeded)
                throw Failure.frameLimitExceeded
            }
            frames.append(partialPayload)
            partialPayload = Data()
            self.expectedPayloadLength = nil
        }
        return frames
    }

    public mutating func finish() throws {
        if let terminalFailure {
            throw terminalFailure
        }
        guard !didFinish else {
            return
        }
        guard headerBytes.isEmpty, expectedPayloadLength == nil, partialPayload.isEmpty else {
            record(.truncatedFrame)
            throw Failure.truncatedFrame
        }
        didFinish = true
    }

    private func frameLength(from header: [UInt8]) -> Int {
        Int(header.reduce(UInt32(0)) { partial, byte in
            (partial << 8) | UInt32(byte)
        })
    }

    private mutating func record(_ failure: Failure) {
        terminalFailure = failure
        headerBytes.removeAll(keepingCapacity: false)
        expectedPayloadLength = nil
        partialPayload.removeAll(keepingCapacity: false)
    }
}
