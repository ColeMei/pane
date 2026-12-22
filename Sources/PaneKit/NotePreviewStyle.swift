import Foundation

/// Where the page put each piece of its sample note, and in what colour (258, `preview-style.ts`).
public struct NotePreviewStyle: Decodable, Sendable {
    public struct Text: Decodable, Sendable {
        public let text: String
        public let x, y, size, weight, kern: CGFloat
        public let italic, strike: Bool
        public let families: [String]
        public let color: [CGFloat]
    }
    public struct Shape: Decodable, Sendable {
        public let x, y, w, h, radius, line: CGFloat
        public let color: [CGFloat]
    }
    public let background: [CGFloat]
    public let texts: [Text]
    public let shapes: [Shape]
}
