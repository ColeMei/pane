import Darwin
import Foundation

/// One note, as the switcher needs to know it.
public struct NoteRecord: Equatable, Sendable {
    public var filename: String
    public var modified: Date
    public var title: String
    public var preview: String
    /// Full text, for body search. `nil` when the note could not be read without blocking — an
    /// evicted note is excluded from full-text search rather than being downloaded to serve a
    /// keystroke (decision 13).
    public var text: String?
    public var availability: NoteAvailability

    public init(
        filename: String,
        modified: Date,
        title: String,
        preview: String,
        text: String?,
        availability: NoteAvailability = .available
    ) {
        self.filename = filename
        self.modified = modified
        self.title = title
        self.preview = preview
        self.text = text
        self.availability = availability
    }
}

/// A switcher row, in the exact shape the web layer's `NoteSummary` expects.
///
/// `Codable` because it crosses the bridge as JSON. Ordering, banding and time formatting are all
/// decided here, in Swift, where they are tested — the web layer draws what it is given (decision 4).
public struct SwitcherRow: Codable, Equatable, Sendable {
    public struct Match: Codable, Equatable, Sendable {
        public var pre: String
        public var hit: String
        public var post: String

        public init(pre: String, hit: String, post: String) {
            self.pre = pre
            self.hit = hit
            self.post = post
        }
    }

    public var filename: String
    public var title: String
    public var time: String
    public var preview: String
    public var band: String?
    public var pinned: Bool?
    public var current: Bool?
    public var match: Match?
    /// Where the query matched the title, as UTF-16 `from, to` pairs in one flat list (249).
    public var titleHits: [Int]?

    /// Public because the Recently Deleted list is built in the app target rather than here — it is
    /// the same row drawn by the same switcher, just sourced from the holding folder (decision 20).
    /// The four optionals default to nil so that caller states its four fields and no more.
    public init(
        filename: String,
        title: String,
        time: String,
        preview: String,
        band: String? = nil,
        pinned: Bool? = nil,
        current: Bool? = nil,
        match: Match? = nil,
        titleHits: [Int]? = nil
    ) {
        self.filename = filename
        self.title = title
        self.time = time
        self.preview = preview
        self.band = band
        self.pinned = pinned
        self.current = current
        self.match = match
        self.titleHits = titleHits
    }
}

/// Everything the ⌘P switcher does to a vault: keeps a cheap index of it, orders it, and answers
/// queries against it.
///
/// The index exists because the switcher's job is 200 notes (decision 23) and full-text search needs
/// their text. Re-reading 200 files per keystroke would be absurd, so files are read once and
/// re-read only when their size or modification date moves. That check is a `stat`, not a read.
public final class NoteIndex {

    /// Maximum rows delivered per switcher page (225, PLAN-0.8.0 D6).
    public static let pageSize = 100

    /// One page of switcher rows produced by `beginQuery` or `nextPage` (225).
    public struct Page: Equatable, Sendable {
        public var generation: Int
        public var query: String
        public var rows: [SwitcherRow]
        /// Total notes matching `query` across the vault (equals `totalNotes` when `query` is empty).
        public var totalMatches: Int
        /// Total notes currently in the vault.
        public var totalNotes: Int
        /// Notes whose bodies have been indexed so far (`< totalNotes` during D5 first-launch build).
        public var indexedNotes: Int
        /// Starting index of `rows` within the frozen ordered list.
        public var offset: Int
        /// True when another page can be fetched from the frozen ordered list (empty query only).
        public var hasMore: Bool

        public init(
            generation: Int,
            query: String,
            rows: [SwitcherRow],
            totalMatches: Int,
            totalNotes: Int,
            indexedNotes: Int? = nil,
            offset: Int,
            hasMore: Bool
        ) {
            self.generation = generation
            self.query = query
            self.rows = rows
            self.totalMatches = totalMatches
            self.totalNotes = totalNotes
            self.indexedNotes = indexedNotes ?? totalNotes
            self.offset = offset
            self.hasMore = hasMore
        }
    }

    /// Cached per note, so `refresh` can skip files that have not moved.
    private struct Entry {
        var record: NoteRecord
        var size: Int
        var modified: Date
        var textFlags: NoteSearch.TextFlags
    }

    private struct FrozenItem {
        let filename: String
        let title: String
        let preview: String
        let activity: Date
        let pinned: Bool
    }

    private struct FrozenQuery {
        let generation: Int
        let query: String
        let items: [FrozenItem]
        let banded: Bool
        let totalNotes: Int
        let current: String?
        let formatContext: NoteOrdering.FormatContext
    }

    private var entries: [String: Entry] = [:]
    private var frozen: FrozenQuery?

    public init() {}

    public var records: [NoteRecord] { entries.values.map(\.record) }

    public func record(_ filename: String) -> NoteRecord? { entries[filename]?.record }

    public var filenames: Set<String> { Set(entries.keys) }

    /// Rebuilds the index from the vault, reading only what changed.
    ///
    /// Never throws for a single unreadable note: one bad file must not empty the switcher. An
    /// evicted note keeps its row — it has a name, a date, and a title from the last time it was
    /// readable, or from its filename if it has never been readable here — it simply drops out of
    /// full-text search until it is downloaded.
    ///
    /// - Parameter availabilityOf: how a note's availability is decided. A seam, and one the bug
    ///   below justifies: eviction cannot be staged in a temporary directory, so without it the one
    ///   transition this method has to get right is the one transition no test can reach.
    @discardableResult
    public func refresh(
        vault: URL,
        availabilityOf: (URL) -> NoteAvailability = VaultIO.availability(of:)
    ) throws -> Set<String> {
        let urls = try VaultIO.listNotes(in: vault)
        var present = Set<String>()

        for url in urls {
            let filename = url.lastPathComponent
            present.insert(filename)

            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = values?.fileSize ?? 0
            let modified = values?.contentModificationDate ?? Date.distantPast

            // Availability belongs in the cache key, and leaving it out was a bug that survived a
            // release. A dataless file reports its **real** size and its **real** mtime — that is
            // the whole point of `VaultIO.availability`, and it means iCloud materialising a note
            // moves neither half of a size-and-mtime key. So a note indexed while it was still
            // downloading stayed indexed as evicted: no title, no body, for the life of the process.
            // On a mac syncing the vault for the first time that is most of the switcher, and the
            // only cure was quitting the app. The extra cost is one `stat` per note per refresh,
            // which is what `availability(of:)` is — it performs no data read and so can never
            // itself trigger the download it is asking about.
            let availability = availabilityOf(url)

            if let existing = entries[filename],
               existing.size == size,
               existing.modified == modified,
               existing.record.availability == availability {
                continue
            }

            var text: String?
            if availability == .available {
                text = try? VaultIO.loadText(url).text
            } else if let cached = entries[filename]?.record.text {
                // Evicted now, but we have read it before. Keeping the text means the note stays
                // searchable rather than silently dropping out of results mid-session.
                text = cached
            }

            // A note we have never been able to read falls back to the phrase in its own filename.
            // Not a title anyone typed, but the row is a landmark rather than a blank.
            let summary = text.map { MarkdownDocument.summary(of: $0) }
                ?? (title: NoteFilename.title(from: filename) ?? "", preview: "")
            entries[filename] = Entry(
                record: NoteRecord(
                    filename: filename,
                    modified: modified,
                    title: summary.title,
                    preview: summary.preview,
                    text: text,
                    availability: availability
                ),
                size: size,
                modified: modified,
                textFlags: text.map(NoteSearch.TextFlags.scan) ?? []
            )
        }

        entries = entries.filter { present.contains($0.key) }
        return present
    }

    /// Updates one note in place, for the buffer the user is typing into.
    ///
    /// Called after every write so the switcher shows the note as it is now, not as it was when the
    /// index last ran — opening ⌘P immediately after typing a title and seeing the old one is the
    /// kind of small lie that makes a tool feel stale.
    public func update(filename: String, text: String, modified: Date) {
        let summary = MarkdownDocument.summary(of: text)
        entries[filename] = Entry(
            record: NoteRecord(
                filename: filename,
                modified: modified,
                title: summary.title,
                preview: summary.preview,
                text: text,
                availability: .available
            ),
            size: text.utf8.count,
            modified: modified,
            textFlags: NoteSearch.TextFlags.scan(text)
        )
    }

    public func forget(_ filename: String) {
        entries.removeValue(forKey: filename)
    }

    /// Drops every cached note record, used when `VaultService` switches vault sessions (222).
    public func reset() {
        entries.removeAll()
        frozen = nil
    }

    // MARK: - Paged queries (225)

    /// Evaluates `query`, freezes its ordered list for empty-query paging, and formats dates,
    /// bands, and snippets ONLY for the returned page of at most `pageSize` rows (225, D6).
    ///
    /// Returns `nil` early when `shouldCancel()` reports a newer query generation has arrived.
    public func beginQuery(
        query: String,
        generation: Int,
        state: AppState,
        current: String?,
        order: Settings.NoteOrder = .modified,
        pageSize: Int = NoteIndex.pageSize,
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = .current,
        shouldCancel: () -> Bool = { false }
    ) -> Page? {
        let limit = max(1, pageSize)
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        let totalNotes = entries.count

        if trimmed.isEmpty {
            var items: [FrozenItem] = []
            items.reserveCapacity(totalNotes)
            var visited = 0
            for entry in entries.values {
                if (visited & 255) == 0, shouldCancel() { return nil }
                visited += 1
                let record = entry.record
                let noteState = state.note(record.filename)
                items.append(FrozenItem(
                    filename: record.filename,
                    title: record.title,
                    preview: record.preview,
                    activity: NoteOrdering.activity(
                        order,
                        filename: record.filename,
                        modified: record.modified,
                        lastOpened: noteState.lastOpened
                    ),
                    pinned: noteState.isPinned
                ))
            }
            if shouldCancel() { return nil }

            items.sort { a, b in
                if a.pinned != b.pinned { return a.pinned }
                if a.activity != b.activity { return a.activity > b.activity }
                return a.filename > b.filename
            }
            if shouldCancel() { return nil }

            let banded = items.count >= NoteOrdering.groupingThreshold
            let fmt = NoteOrdering.FormatContext(now: now, calendar: calendar, locale: locale)
            let frozenQuery = FrozenQuery(
                generation: generation,
                query: query,
                items: items,
                banded: banded,
                totalNotes: totalNotes,
                current: current,
                formatContext: fmt
            )
            self.frozen = frozenQuery
            let end = min(limit, items.count)
            let pageRows = materialize(frozenQuery, range: 0..<end)
            return Page(
                generation: generation,
                query: query,
                rows: pageRows,
                totalMatches: items.count,
                totalNotes: totalNotes,
                offset: 0,
                hasMore: end < items.count
            )
        }

        // Non-empty query: score matches, sort by relevance then recency, and format only the best
        // `limit` rows (dates and body snippets are never built for rows outside the cap) (225).
        struct Scored {
            let record: NoteRecord
            let activity: Date
            let pinned: Bool
            let bodyRange: Range<String.Index>?
            let score: Int
        }

        let prepared = NoteSearch.PreparedQuery(trimmed)
        var scored: [Scored] = []
        var visited = 0
        for entry in entries.values {
            if (visited & 255) == 0, shouldCancel() { return nil }
            visited += 1
            let record = entry.record
            guard let hit = NoteSearch.score(
                record: record, query: prepared, textFlags: entry.textFlags
            ) else { continue }
            let noteState = state.note(record.filename)
            scored.append(Scored(
                record: record,
                activity: NoteOrdering.activity(
                    order,
                    filename: record.filename,
                    modified: record.modified,
                    lastOpened: noteState.lastOpened
                ),
                pinned: noteState.isPinned,
                bodyRange: hit.bodyRange,
                score: hit.score
            ))
        }
        if shouldCancel() { return nil }

        scored.sort { a, b in
            if a.score != b.score { return a.score > b.score }
            if a.activity != b.activity { return a.activity > b.activity }
            return a.record.filename > b.record.filename
        }
        if shouldCancel() { return nil }

        self.frozen = nil
        let fmt = NoteOrdering.FormatContext(now: now, calendar: calendar, locale: locale)
        let end = min(limit, scored.count)
        var pageRows: [SwitcherRow] = []
        pageRows.reserveCapacity(end)
        for item in scored[0..<end] {
            let match: SwitcherRow.Match? = item.bodyRange.flatMap { range in
                item.record.text.map { NoteSearch.snippet(in: $0, range: range) }
            }
            pageRows.append(SwitcherRow(
                filename: item.record.filename,
                title: item.record.title,
                time: fmt.relativeTime(item.activity),
                preview: item.record.preview,
                band: nil,
                pinned: item.pinned ? true : nil,
                current: item.record.filename == current ? true : nil,
                match: match,
                titleHits: match == nil ? NoteSearch.titleHits(in: item.record.title, query: trimmed) : nil
            ))
        }

        return Page(
            generation: generation,
            query: query,
            rows: pageRows,
            totalMatches: scored.count,
            totalNotes: totalNotes,
            offset: 0,
            hasMore: false
        )
    }

    /// Slices the next page from the frozen empty-query list for `generation`, formatting dates and
    /// bands only for the requested slice (225).
    public func nextPage(
        generation: Int,
        offset: Int,
        pageSize: Int = NoteIndex.pageSize
    ) -> Page? {
        guard let frozen,
              frozen.generation == generation,
              offset >= 0,
              offset < frozen.items.count
        else { return nil }
        let end = min(offset + max(1, pageSize), frozen.items.count)
        return Page(
            generation: generation,
            query: frozen.query,
            rows: materialize(frozen, range: offset..<end),
            totalMatches: frozen.items.count,
            totalNotes: frozen.totalNotes,
            offset: offset,
            hasMore: end < frozen.items.count
        )
    }

    private func materialize(_ frozen: FrozenQuery, range: Range<Int>) -> [SwitcherRow] {
        var rows: [SwitcherRow] = []
        rows.reserveCapacity(range.count)
        for item in frozen.items[range] {
            let band: String? = frozen.banded
                ? frozen.formatContext.label(
                    for: frozen.formatContext.band(modified: item.activity, isPinned: item.pinned)
                )
                : nil
            rows.append(SwitcherRow(
                filename: item.filename,
                title: item.title,
                time: frozen.formatContext.relativeTime(item.activity),
                preview: item.preview,
                band: band,
                pinned: item.pinned ? true : nil,
                current: item.filename == frozen.current ? true : nil,
                match: nil
            ))
        }
        return rows
    }

    // MARK: - Rows

    /// The rows the switcher shows, ordered, banded and formatted.
    ///
    /// - Parameters:
    ///   - query: what is in the search field. Empty means "everything, by recency".
    ///   - state: supplies pins and `lastOpened`.
    ///   - current: the note open in this pane, badged rather than hidden.
    ///   - order: which clock counts as "recent" (decision 104). Whichever it picks is the one value
    ///     the rows are sorted by, banded by and labelled with — see `NoteOrdering.activity`.
    public func rows(
        query: String,
        state: AppState,
        current: String?,
        order: Settings.NoteOrder = .modified,
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> [SwitcherRow] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)

        struct Scored {
            let record: NoteRecord
            let activity: Date
            let pinned: Bool
            let bodyRange: Range<String.Index>?
            let score: Int
        }

        var scored: [Scored] = []
        if trimmed.isEmpty {
            scored.reserveCapacity(entries.count)
            for entry in entries.values {
                let record = entry.record
                let noteState = state.note(record.filename)
                scored.append(Scored(
                    record: record,
                    activity: NoteOrdering.activity(
                        order,
                        filename: record.filename,
                        modified: record.modified,
                        lastOpened: noteState.lastOpened
                    ),
                    pinned: noteState.isPinned,
                    bodyRange: nil,
                    score: 0
                ))
            }
        } else {
            let prepared = NoteSearch.PreparedQuery(trimmed)
            for entry in entries.values {
                let record = entry.record
                guard let hit = NoteSearch.score(
                    record: record, query: prepared, textFlags: entry.textFlags
                ) else { continue }
                let noteState = state.note(record.filename)
                scored.append(Scored(
                    record: record,
                    activity: NoteOrdering.activity(
                        order,
                        filename: record.filename,
                        modified: record.modified,
                        lastOpened: noteState.lastOpened
                    ),
                    pinned: noteState.isPinned,
                    bodyRange: hit.bodyRange,
                    score: hit.score
                ))
            }
        }

        // With a query the order is relevance, then recency. Without one it is pins, then recency.
        scored.sort { a, b in
            if trimmed.isEmpty {
                if a.pinned != b.pinned { return a.pinned }
            } else if a.score != b.score {
                return a.score > b.score
            }
            if a.activity != b.activity { return a.activity > b.activity }
            return a.record.filename > b.record.filename
        }

        // Bands are landmarks for a recency-ordered scroll. A search result list is ordered by
        // relevance, so a "Today" header over it would be describing an order that isn't there —
        // bands are suppressed while searching, and the row's time column carries the date instead.
        let banded = trimmed.isEmpty && scored.count >= NoteOrdering.groupingThreshold
        let fmt = NoteOrdering.FormatContext(now: now, calendar: calendar, locale: locale)

        return scored.map { item in
            let band: String? = banded
                ? fmt.label(for: fmt.band(modified: item.activity, isPinned: item.pinned))
                : nil
            let match: SwitcherRow.Match? = item.bodyRange.flatMap { range in
                item.record.text.map { NoteSearch.snippet(in: $0, range: range) }
            }

            return SwitcherRow(
                filename: item.record.filename,
                title: item.record.title,
                time: fmt.relativeTime(item.activity),
                preview: item.record.preview,
                band: band,
                pinned: item.pinned ? true : nil,
                current: item.record.filename == current ? true : nil,
                match: match,
                titleHits: match == nil ? NoteSearch.titleHits(in: item.record.title, query: trimmed) : nil
            )
        }
    }
}

/// Matching a query against a note: fuzzy on the title, literal on the body.
///
/// Two different algorithms because they answer two different questions. A title is short and you
/// half-remember it, so subsequence matching with a typo's worth of slack is right. A body is long
/// and you remember an exact phrase from it, so a literal substring — shown as a highlighted
/// snippet — is right. Fuzzy body matching would return everything.
public enum NoteSearch {

    public struct Hit: Equatable, Sendable {
        public var score: Int
        public var snippet: SwitcherRow.Match?

        public init(score: Int, snippet: SwitcherRow.Match?) {
            self.score = score
            self.snippet = snippet
        }
    }

    /// Lightweight per-note UTF-8 properties scanned once at index time so fast ASCII / CJK byte
    /// scans know when to fall back to general Unicode matching (224).
    public struct TextFlags: OptionSet, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }

        /// Contains Kelvin Sign `K` (U+212A, UTF-8 `E2 84 AA`), which lowercases to ASCII `'k'`.
        public static let hasKelvin = TextFlags(rawValue: 1 << 0)
        /// Contains a CJK Compatibility Ideograph (`EF A4..AB` or `F0 AF`), which canonically
        /// equals a BMP CJK Unified Ideograph.
        public static let hasCompatIdeograph = TextFlags(rawValue: 1 << 1)

        public static func scan(_ text: String) -> TextFlags {
            let scanned: TextFlags? = text.utf8.withContiguousStorageIfAvailable { buf in
                var flags: TextFlags = []
                let n = buf.count
                var i = 0
                while i < n {
                    let b = buf[i]
                    if b < 0x80 {
                        i += 1
                        continue
                    }
                    if b == 0xE2, i + 2 < n, buf[i + 1] == 0x84, buf[i + 2] == 0xAA {
                        flags.insert(.hasKelvin)
                    } else if b == 0xEF, i + 1 < n, buf[i + 1] >= 0xA4 && buf[i + 1] <= 0xAB {
                        flags.insert(.hasCompatIdeograph)
                    } else if b == 0xF0, i + 1 < n, buf[i + 1] == 0xAF {
                        flags.insert(.hasCompatIdeograph)
                    }
                    i += 1
                }
                return flags
            }
            if let scanned { return scanned }
            var flags: TextFlags = []
            for scalar in text.unicodeScalars {
                let v = scalar.value
                if v == 0x212A { flags.insert(.hasKelvin) }
                else if (0xF900...0xFAFF).contains(v) || (0x2F800...0x2FA1F).contains(v) {
                    flags.insert(.hasCompatIdeograph)
                }
            }
            return flags
        }
    }

    /// Precomputed query representation shared across every note in one search (224).
    public struct PreparedQuery: Sendable {
        public let raw: String
        let lower: String
        let fuzzyNeedle: [Character]
        let fuzzyNeedleASCII: [UInt8]?
        let fuzzyContainsK: Bool
        let bodyASCII: [UInt8]?
        let bodyBMHSkip: [Int]
        let bodyContainsK: Bool
        /// Non-ASCII query composed strictly of case- and canonically-invariant CJK Unified
        /// Ideographs (`U+3400..U+4DBF`, `U+4E00..U+9FFF`), eligible for exact `memmem` UTF-8 scan.
        let bodyExactUTF8: [UInt8]?
        /// UTF-8 bytes of the first CJK ideograph in `fuzzyNeedle`, used to fast-reject non-matching
        /// titles/filenames for both 1-char (`雪`) and multi-char (`東京`) CJK queries without
        /// allocating `Array(candidate.lowercased())` (224).
        let fuzzyFirstCJKUTF8: [UInt8]?

        public init(_ query: String) {
            self.raw = query
            let lowered = query.lowercased()
            self.lower = lowered

            let fuzzyChars = Array(lowered.filter { !$0.isWhitespace })
            self.fuzzyNeedle = fuzzyChars
            if !fuzzyChars.isEmpty && fuzzyChars.allSatisfy({ $0.isASCII && $0.utf8.count == 1 }) {
                let bytes = fuzzyChars.map { $0.utf8.first! }
                self.fuzzyNeedleASCII = bytes
                self.fuzzyContainsK = bytes.contains(0x6B)
            } else {
                self.fuzzyNeedleASCII = nil
                self.fuzzyContainsK = false
            }

            let lowerBytes = Array(lowered.utf8)
            if !lowerBytes.isEmpty && lowerBytes.allSatisfy({ $0 < 0x80 }) {
                self.bodyASCII = lowerBytes
                self.bodyContainsK = lowerBytes.contains(0x6B)
                var skip = [Int](repeating: lowerBytes.count, count: 256)
                let last = lowerBytes.count - 1
                for i in 0..<last {
                    let b = Int(lowerBytes[i])
                    skip[b] = last - i
                    if b >= 0x61 && b <= 0x7A {
                        skip[b - 32] = last - i
                    }
                }
                self.bodyBMHSkip = skip
                self.bodyExactUTF8 = nil
                self.fuzzyFirstCJKUTF8 = nil
            } else {
                self.bodyASCII = nil
                self.bodyBMHSkip = []
                self.bodyContainsK = false
                if !lowered.isEmpty && lowered.unicodeScalars.allSatisfy({
                    let v = $0.value
                    return (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v)
                }) {
                    self.bodyExactUTF8 = lowerBytes
                    self.fuzzyFirstCJKUTF8 = fuzzyChars.first.map { Array($0.utf8) }
                } else {
                    self.bodyExactUTF8 = nil
                    self.fuzzyFirstCJKUTF8 = nil
                }
            }
        }
    }

    public struct ScoredMatch: Sendable {
        public var score: Int
        public var bodyRange: Range<String.Index>?
    }

    /// Visual-column budget either side of a body hit: narrow characters count as 1, East Asian
    /// wide/fullwidth characters as 2, so CJK snippets lead with ~12 characters instead of 24 wide
    /// glyphs that would push the highlighted hit past the right ellipsis of a 460 px row (213).
    static let snippetLead = 24
    static let snippetTrail = 48

    /// Approximate display column width in a proportional UI font: 2 for CJK/Kana/Hangul/fullwidth
    /// scalars, 1 otherwise (213).
    static func displayWidth(of character: Character) -> Int {
        guard let scalar = character.unicodeScalars.first else { return 1 }
        let v = scalar.value
        if (0x1100...0x115F).contains(v) ||
           (0x2E80...0x303E).contains(v) ||
           (0x3041...0x33FF).contains(v) ||
           (0x3400...0x4DBF).contains(v) ||
           (0x4E00...0x9FFF).contains(v) ||
           (0xAC00...0xD7A3).contains(v) ||
           (0xF900...0xFAFF).contains(v) ||
           (0xFE10...0xFE6F).contains(v) ||
           (0xFF01...0xFF60).contains(v) ||
           (0xFFE0...0xFFE6).contains(v) ||
           (0x20000...0x2FFFD).contains(v) ||
           (0x30000...0x3FFFD).contains(v) {
            return 2
        }
        return 1
    }

    public static func match(record: NoteRecord, query: String) -> Hit? {
        let prepared = PreparedQuery(query)
        let flags = record.text.map(TextFlags.scan) ?? []
        guard let scored = score(record: record, query: prepared, textFlags: flags) else {
            return nil
        }
        let match = scored.bodyRange.flatMap { range in
            record.text.map { snippet(in: $0, range: range) }
        }
        return Hit(score: scored.score, snippet: match)
    }

    /// Scores one note against a precomputed query without building the snippet string (224).
    public static func score(
        record: NoteRecord,
        query: PreparedQuery,
        textFlags: TextFlags
    ) -> ScoredMatch? {
        // A title hit always beats a body hit, and keeps the first-line preview: the row already
        // shows why it matched.
        if let titleScore = fuzzyScore(candidate: record.title, prepared: query) {
            return ScoredMatch(score: 1_000 + titleScore, bodyRange: nil)
        }

        // Then the filename, so the date-stamped name is searchable ("2026-08" finds August).
        if let nameScore = fuzzyScore(candidate: record.filename, prepared: query) {
            return ScoredMatch(score: 500 + nameScore, bodyRange: nil)
        }

        guard let text = record.text,
              let body = bodyMatch(in: text, query: query, flags: textFlags) else {
            return nil
        }
        return ScoredMatch(score: body.score, bodyRange: body.range)
    }

    // MARK: - Fuzzy title matching

    /// Subsequence match with a score, or nil when the query's characters do not appear in order.
    ///
    /// Scoring rewards the two things that separate a match you meant from one you didn't: characters
    /// that land consecutively, and characters that land at the start of a word. "wknotes" should
    /// find "Weekly notes" ahead of a note that merely contains those letters scattered through it.
    public static func fuzzyScore(candidate: String, query: String) -> Int? {
        fuzzyScore(candidate: candidate, prepared: PreparedQuery(query))
    }

    static func fuzzyScore(candidate: String, prepared: PreparedQuery) -> Int? {
        let needle = prepared.fuzzyNeedle
        guard !needle.isEmpty else { return 0 }
        guard !candidate.isEmpty else { return nil }

        // Fast zero-allocation UTF-8 rejection before touching `Character` or `lowercased()`.
        if let needleASCII = prepared.fuzzyNeedleASCII {
            let possible: Bool? = candidate.utf8.withContiguousStorageIfAvailable { buf in
                guard let base = buf.baseAddress else { return false }
                let n = buf.count
                let m = needleASCII.count
                return needleASCII.withUnsafeBufferPointer { pat in
                    guard let pBase = pat.baseAddress else { return false }
                    var ni = 0
                    var want = pBase[0]
                    var i = 0
                    while i < n {
                        let b = base[i]
                        if b < 0x80 {
                            let low = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                            if low == want {
                                ni += 1
                                if ni == m { return true }
                                want = pBase[ni]
                            }
                        } else if prepared.fuzzyContainsK, b == 0xE2, i + 2 < n,
                                  base[i + 1] == 0x84, base[i + 2] == 0xAA {
                            // Kelvin sign `K` lowercases to `'k'`: fall through to exact Character score.
                            return true
                        }
                        i += 1
                    }
                    return false
                }
            }
            if possible == false { return nil }
        } else if let firstCJK = prepared.fuzzyFirstCJKUTF8 {
            // Any CJK subsequence match must contain its first ideograph; quick byte probe rejects
            // non-matching titles/filenames for both 1-char (`雪`) and multi-char (`東京`) queries.
            let possible: Bool? = candidate.utf8.withContiguousStorageIfAvailable { buf in
                guard let base = buf.baseAddress else { return false }
                if memchr(base, 0xEF, buf.count) != nil || memchr(base, 0xF0, buf.count) != nil {
                    return true
                }
                return firstCJK.withUnsafeBufferPointer { pat in
                    guard let pBase = pat.baseAddress else { return false }
                    return memmem(base, buf.count, pBase, pat.count) != nil
                }
            }
            if possible == false { return nil }
        }

        let haystack = Array(candidate.lowercased())
        guard !haystack.isEmpty else { return nil }

        var score = 0
        var h = 0
        var lastMatch = -2

        for c in needle {
            var found = false
            while h < haystack.count {
                if haystack[h] == c {
                    score += 1
                    if h == lastMatch + 1 { score += 4 }               // consecutive run
                    if h == 0 || !haystack[h - 1].isLetter && !haystack[h - 1].isNumber {
                        score += 3                                      // start of a word
                    }
                    lastMatch = h
                    h += 1
                    found = true
                    break
                }
                h += 1
            }
            if !found { return nil }
        }

        // A short title that matched is a better answer than a long one that also did.
        return score + max(0, 20 - haystack.count / 4)
    }

    /// The part of a title a query matched, as UTF-16 `from, to` pairs, or nil when it did not (249).
    ///
    /// The query as typed wins when the title contains it. Otherwise these are the letters
    /// `fuzzyScore` used, joined into runs. Only called for the rows of a page.
    public static func titleHits(in title: String, query: String) -> [Int]? {
        guard !query.isEmpty else { return nil }
        if let whole = title.range(of: query, options: .caseInsensitive) {
            let range = NSRange(whole, in: title)
            return [range.location, range.location + range.length]
        }
        let needle = Array(query.lowercased().filter { !$0.isWhitespace })
        let lowered = Array(title.lowercased())
        // A letter that changes length in lowercase would put every offset after it wrong.
        guard !needle.isEmpty, lowered.count == title.count else { return nil }
        var hits: [Int] = []
        var next = 0
        var offset = 0
        for (character, low) in zip(title, lowered) {
            let end = offset + character.utf16.count
            if next < needle.count, low == needle[next] {
                next += 1
                if hits.last == offset { hits[hits.count - 1] = end } else { hits += [offset, end] }
            }
            offset = end
        }
        return next == needle.count ? hits : nil
    }

    // MARK: - Body matching

    struct BodyHit {
        var score: Int
        var match: SwitcherRow.Match
    }

    @inline(__always)
    private static func asciiLower(_ b: UInt8) -> UInt8 {
        (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
    }

    /// Validates that UTF-8 offsets `[bStart ..< bEnd]` land on exact `Character` boundaries so a
    /// match never splits a CRLF pair or a combining sequence (`e` inside `e\u{0301}`).
    private static func characterRange(
        in text: String,
        utf8 buf: UnsafeBufferPointer<UInt8>,
        start bStart: Int,
        end bEnd: Int
    ) -> Range<String.Index>? {
        let n = buf.count
        let startFastOK = bStart == 0
            || (buf[bStart - 1] < 0x80 && buf[bStart] < 0x80
                && !(buf[bStart - 1] == 0x0D && buf[bStart] == 0x0A))
        let endFastOK = bEnd == n
            || (buf[bEnd - 1] < 0x80 && buf[bEnd] < 0x80
                && !(buf[bEnd - 1] == 0x0D && buf[bEnd] == 0x0A))

        let sUTF8 = text.utf8.index(text.utf8.startIndex, offsetBy: bStart)
        let eUTF8 = text.utf8.index(sUTF8, offsetBy: bEnd - bStart)
        if startFastOK && endFastOK {
            return sUTF8..<eUTF8
        }
        guard let lower = String.Index(sUTF8, within: text),
              let upper = String.Index(eUTF8, within: text) else {
            return nil
        }
        return lower..<upper
    }

    /// Counts `Character`s before `index`, capped at `limit` (3980, where `200 - start / 20 == 1`).
    private static func characterOffset(of index: String.Index, in text: String, cap limit: Int = 3980) -> Int {
        let byteDist = text.utf8.distance(from: text.utf8.startIndex, to: index)
        if byteDist == 0 { return 0 }
        // Fast pure-ASCII prefix without CRLF: byte offset == Character offset in O(1) per byte.
        let asciiCount: Int = text.utf8.withContiguousStorageIfAvailable { buf -> Int in
            let scanEnd = min(byteDist, buf.count)
            var i = 0
            while i < scanEnd {
                let b = buf[i]
                if b >= 0x80 || b == 0x0D { return -1 }
                i += 1
                if i >= limit { return limit }
            }
            return scanEnd
        } ?? -1
        if asciiCount >= 0 { return asciiCount }
        var cur = text.startIndex
        var count = 0
        while cur < index && count < limit {
            cur = text.index(after: cur)
            count += 1
        }
        return count
    }

    /// Literal, case-insensitive body search without building `[Character]` arrays or per-position
    /// slices (224, PLAN-0.8.0 D7).
    static func bodyMatch(
        in text: String,
        query: PreparedQuery,
        flags: TextFlags
    ) -> (range: Range<String.Index>, score: Int)? {
        guard !query.lower.isEmpty else { return nil }

        // Path 1: pure ASCII query via Boyer-Moore-Horspool directly over contiguous UTF-8 bytes.
        if let pat = query.bodyASCII,
           !(query.bodyContainsK && flags.contains(.hasKelvin)) {
            var found: Range<String.Index>?
            let ranFast: Bool = text.utf8.withContiguousStorageIfAvailable { buf in
                let n = buf.count
                let m = pat.count
                guard m <= n, let base = buf.baseAddress else { return true }
                let last = m - 1
                return pat.withUnsafeBufferPointer { patBuf in
                    query.bodyBMHSkip.withUnsafeBufferPointer { skipBuf in
                        guard let pBase = patBuf.baseAddress, let sBase = skipBuf.baseAddress else { return true }
                        let lastPat = pBase[last]
                        let limit = n - m
                        var pos = 0
                        while pos <= limit {
                            let bLast = base[pos + last]
                            if asciiLower(bLast) == lastPat {
                                var j = last - 1
                                while j >= 0 && asciiLower(base[pos + j]) == pBase[j] {
                                    j -= 1
                                }
                                if j < 0 {
                                    if let range = characterRange(in: text, utf8: buf, start: pos, end: pos + m) {
                                        found = range
                                        return true
                                    }
                                    pos += 1
                                    continue
                                }
                            }
                            pos += sBase[Int(bLast)]
                        }
                        return true
                    }
                }
            } ?? false
            if ranFast {
                guard let range = found else { return nil }
                let startChars = characterOffset(of: range.lowerBound, in: text)
                return (range, max(1, 200 - startChars / 20))
            }
        }

        // Path 2: case- and canonically-invariant CJK ideograph query via SIMD `memmem`.
        if let pat = query.bodyExactUTF8, !flags.contains(.hasCompatIdeograph) {
            var found: Range<String.Index>?
            let ranFast: Bool = text.utf8.withContiguousStorageIfAvailable { buf in
                let n = buf.count
                let m = pat.count
                guard m <= n, let base = buf.baseAddress else { return true }
                return pat.withUnsafeBufferPointer { patBuf in
                    guard let pBase = patBuf.baseAddress else { return true }
                    var pos = 0
                    while pos <= n - m {
                        guard let hitPtr = memmem(base + pos, n - pos, pBase, m) else {
                            return true
                        }
                        let hitOffset = UnsafeRawPointer(hitPtr) - UnsafeRawPointer(base)
                        if let range = characterRange(in: text, utf8: buf, start: hitOffset, end: hitOffset + m) {
                            found = range
                            return true
                        }
                        pos = hitOffset + 1
                    }
                    return true
                }
            } ?? false
            if ranFast {
                guard let range = found else { return nil }
                let startChars = characterOffset(of: range.lowerBound, in: text)
                return (range, max(1, 200 - startChars / 20))
            }
        }

        // Path 3: general Unicode (accented Latin, decomposed NFD, Hangul, Kana dakuten, Kelvin,
        // compatibility ideographs) using Foundation range search + grapheme-boundary verification.
        return generalUnicodeBodyMatch(in: text, query: query)
    }

    private static func generalUnicodeBodyMatch(
        in text: String,
        query: PreparedQuery
    ) -> (range: Range<String.Index>, score: Int)? {
        var searchStart = text.startIndex
        while searchStart < text.endIndex {
            guard let range = text.range(
                of: query.raw,
                options: [.caseInsensitive],
                range: searchStart..<text.endIndex
            ) else {
                return nil
            }
            if let lower = String.Index(range.lowerBound, within: text),
               let upper = String.Index(range.upperBound, within: text),
               text[lower..<upper].lowercased() == query.lower {
                let startChars = characterOffset(of: lower, in: text)
                return (lower..<upper, max(1, 200 - startChars / 20))
            }
            let next = text.unicodeScalars.index(after: range.lowerBound)
            if next <= searchStart { break }
            searchStart = next
        }
        return nil
    }

    /// Cuts the highlighted snippet around `range` using `String.Index` without allocating
    /// `[Character]`, respecting 213's CJK display-width budget (224).
    public static func snippet(in text: String, range: Range<String.Index>) -> SwitcherRow.Match {
        var preStart = range.lowerBound
        var leadWidth = 0
        while preStart > text.startIndex {
            let prev = text.index(before: preStart)
            let w = displayWidth(of: text[prev])
            if leadWidth + w > snippetLead { break }
            leadWidth += w
            preStart = prev
        }

        var postEnd = range.upperBound
        var trailWidth = 0
        while postEnd < text.endIndex {
            let w = displayWidth(of: text[postEnd])
            if trailWidth + w > snippetTrail { break }
            trailWidth += w
            postEnd = text.index(after: postEnd)
        }

        var pre = collapseWhitespace(text[preStart..<range.lowerBound])
        var post = collapseWhitespace(text[range.upperBound..<postEnd])
        if preStart != text.startIndex { pre = "…" + pre }
        if postEnd != text.endIndex { post += "…" }

        return SwitcherRow.Match(pre: pre, hit: String(text[range]), post: post)
    }

    static func bodySnippet(text: String, query: String) -> BodyHit? {
        let prepared = PreparedQuery(query)
        let flags = TextFlags.scan(text)
        guard let found = bodyMatch(in: text, query: prepared, flags: flags) else { return nil }
        return BodyHit(score: found.score, match: snippet(in: text, range: found.range))
    }

    static func collapseWhitespace<S: StringProtocol>(_ s: S) -> String {
        var out = ""
        out.reserveCapacity(s.utf8.count)
        var lastWasSpace = false
        for c in s {
            if c.isWhitespace {
                if !lastWasSpace { out.append(" ") }
                lastWasSpace = true
            } else {
                out.append(c)
                lastWasSpace = false
            }
        }
        return out
    }
}
