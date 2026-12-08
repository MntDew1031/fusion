import Foundation

/// Position and size only. A saved frame supplies no pane or document authority.
public struct WorkspacePaneFrame: Codable, Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init?(x: Double, y: Double, width: Double, height: Double) {
        guard x.isFinite, y.isFinite, abs(x) <= 100_000, abs(y) <= 100_000,
              (1...10_000).contains(width), (1...10_000).contains(height) else { return nil }
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    private enum CodingKeys: String, CodingKey { case x, y, width, height }

    public init(from decoder: Decoder) throws {
        try rejectUnexpectedKeys(in: decoder, allowing: ["x", "y", "width", "height"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard let frame = try Self(x: values.decode(Double.self, forKey: .x),
                                   y: values.decode(Double.self, forKey: .y),
                                   width: values.decode(Double.self, forKey: .width),
                                   height: values.decode(Double.self, forKey: .height)) else {
            throw WorkspaceLayoutError.invalidWorkPanel
        }
        self = frame
    }
}
