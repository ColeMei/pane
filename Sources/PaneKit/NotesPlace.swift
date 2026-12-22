import Foundation

/// Where "Keep notes on" says the notes are: iCloud Drive, or anywhere else on this Mac (21, 258).
public enum NotesPlace: Sendable {
    case thisMac, iCloudDrive

    public init(of vault: URL) {
        self = vault.standardizedFileURL.path.contains("/Library/Mobile Documents/com~apple~CloudDocs/")
            ? .iCloudDrive : .thisMac
    }

    /// The side to move the notes to, or `nil` when that is where they are. A segment pressed again sends
    /// its action again, and from a folder of the user's own that offered to move every note.
    public static func move(from vault: URL, pressing side: NotesPlace) -> NotesPlace? {
        NotesPlace(of: vault) == side ? nil : side
    }
}
