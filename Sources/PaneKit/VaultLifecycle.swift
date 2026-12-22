import Foundation

/// Whether the vault may be created, and what to do when it is not there.
///
/// This is decision 13, and its whole point is one distinction: a vault that has never existed and a
/// vault that has been destroyed look identical on disk, and Pane must not treat them the same. The
/// first gets a folder and a welcome note. The second gets asked, because silently recreating it
/// produces an empty panel that is indistinguishable from every note being gone — which is the worst
/// bug this product could have.
///
/// The two are told apart by `AppState.vaultEverCreated`, a flag set once and never cleared. It lives
/// in Application Support, not in the vault, so deleting the vault cannot also delete the evidence
/// that it used to be there.
public enum VaultLifecycle {

    public enum Situation: Equatable, Sendable {
        /// The folder is there. Nothing to do.
        case ready
        /// Never created one. Make it, with a welcome note.
        case firstLaunch
        /// We made one before and it is gone. Ask — never recreate.
        case vaultMissing(URL)
        /// The path exists but is a file, not a directory. Also an ask, for the same reason.
        case pathIsNotADirectory(URL)
    }

    public static func situation(
        vault: URL,
        everCreated: Bool,
        fileManager: FileManager = .default
    ) -> Situation {
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: vault.path, isDirectory: &isDirectory) {
            return isDirectory.boolValue ? .ready : .pathIsNotADirectory(vault)
        }
        return everCreated ? .vaultMissing(vault) : .firstLaunch
    }

    /// Creates the vault folder and drops the welcome note in it.
    ///
    /// - Returns: the welcome note's filename, so the first summon can open it.
    @discardableResult
    public static func create(
        vault: URL,
        welcome text: String = WelcomeNote.text(),
        now: Date = Date(),
        fileManager: FileManager = .default
    ) throws -> String {
        try fileManager.createDirectory(at: vault, withIntermediateDirectories: true)

        // Honour a vault that already has notes in it — someone pointing Pane at an existing folder
        // of markdown should not get a welcome note they did not ask for.
        let existing = (try? VaultIO.listNotes(in: vault)) ?? []
        guard existing.isEmpty else { return existing[0].lastPathComponent }

        let filename = NoteFilename.unique(
            title: MarkdownDocument.title(of: text),
            date: now,
            existing: []
        )
        try VaultIO.write(text: text, to: vault.appendingPathComponent(filename), expectedHash: nil)
        return filename
    }

    public enum DrainOutcome: Equatable, Sendable {
        /// Every pending write landed on disk before the deadline.
        case drained
        /// The write lane did not finish within the timeout (222).
        case timedOut
        /// The write lane finished, but an unsaved edit or draft failed to persist (222).
        case failed
    }

    public enum MoveError: Error, Equatable, Sendable {
        /// Pending writes did not finish within the drain timeout, so no files were moved (222).
        case pendingWritesTimedOut
        /// A pending write failed to persist, so no files were moved (222).
        case pendingWriteFailed
    }

    /// Moves every `.md` file from `source` to `destination` after draining pending writes (140, 222).
    ///
    /// Stops before creating `destination` or moving any note if `drainBeforeMove()` does not
    /// return `.drained`, and stops at the first file-move failure rather than scattering notes
    /// across two folders.
    public static func moveNotes(
        from source: URL,
        to destination: URL,
        fileManager: FileManager = .default,
        drainBeforeMove: () -> DrainOutcome
    ) throws {
        switch drainBeforeMove() {
        case .drained:
            break
        case .timedOut:
            throw MoveError.pendingWritesTimedOut
        case .failed:
            throw MoveError.pendingWriteFailed
        }
        try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
        for note in try VaultIO.listNotes(in: source) {
            let target = destination.appendingPathComponent(note.lastPathComponent)
            guard !fileManager.fileExists(atPath: target.path) else {
                // Same filename on both sides. Frozen filenames (decision 2) make this a genuine
                // collision rather than a coincidence, so leave both alone and let the user look.
                continue
            }
            try fileManager.moveItem(at: note, to: target)
        }
    }
}

/// The first thing Pane ever shows: three things to try, then a line to write on (129, 260).
///
/// It fits the first 460×460 pane whole, because the pane opens at the caret and that is the last line.
/// It names no folder, which would be a lie once the notes move. An ordinary note, never written twice.
public enum WelcomeNote {
    /// The keys are the ones in force: this can be made again long after they were changed (68).
    public static func text(
        summon: String = Hotkey.defaultSummon.displayString,
        grow: String = Settings.symbols(for: Settings.standardShortcuts["autoSizing"] ?? ""),
        delete: String = Settings.symbols(for: Settings.standardShortcuts["deleteNote"] ?? "")
    ) -> String {
        """
        # Welcome to Pane

        A note that's always one key away. Try these, and tick them as you go.

        - [ ] **\(summon)** hides Pane. Press it again and Pane is back.
        - [ ] **⌘N** starts a note. **⌘P** finds this one again.
        - [ ] **⌘K** shows everything else Pane can do.

        Type `-` and a space for a list, `#` for a heading. Every note is a plain `.md` file \
        in a folder you own. **\(grow)** lets Pane grow with your note, and **\(delete)** deletes this one.

        ## Now write something

        """
    }

    public static func text(for settings: Settings) -> String {
        text(
            summon: settings.summonHotkey.displayString,
            grow: Settings.symbols(for: settings.shortcut("autoSizing")),
            delete: Settings.symbols(for: settings.shortcut("deleteNote"))
        )
    }

    /// The empty line under the last heading.
    public static func caret(in text: String) -> Int { text.utf16.count }

    /// The welcome note among these files, if one is still there.
    public static func filename(in filenames: [String]) -> String? {
        let slug = NoteFilename.slug(from: MarkdownDocument.title(of: text()))
        return filenames.first {
            $0.range(of: "^\\d{4}-\\d{2}-\\d{2}-\\d{4}-\(slug)(-\\d+)?\\.md$", options: .regularExpression) != nil
        }
    }
}
