import Foundation

/// The notes this pane has shown, the latest last, each once. ⌘P opens on the one before (268).
///
/// Not the ⌘[ history: after a step back, the note before this one is ahead of it there.
public struct ShownNotes: Equatable, Sendable {
    public private(set) var names: [String] = []
    private static let limit = 50

    public init() {}

    public mutating func show(_ name: String) {
        forget(name)
        names.append(name)
        if names.count > Self.limit { names.removeFirst(names.count - Self.limit) }
    }

    public mutating func rename(_ old: String, to new: String) {
        names = names.map { $0 == old ? new : $0 }
    }

    public mutating func forget(_ name: String) { names.removeAll { $0 == name } }

    public mutating func clear() { names.removeAll() }

    /// The last note shown that is not `current`, which is nil for a draft.
    public func before(_ current: String?) -> String? { names.last { $0 != current } }
}
