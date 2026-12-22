import Foundation
import PaneKit

private func indexVault() -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pane-index-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

/// Eviction cannot be staged on a temporary directory — a dataless file needs a real file provider —
/// so the tests below stage it in the one place the index actually asks about it. Everything else is
/// a real file on a real disk: the point of the exercise is the cache key, not the syscall.
private func stagedAvailability(evicted: Set<String>) -> (URL) -> NoteAvailability {
    { url in
        guard evicted.contains(url.lastPathComponent) else { return VaultIO.availability(of: url) }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return .evicted(logicalSize: size)
    }
}

private func row(_ index: NoteIndex, _ filename: String) -> NoteRecord? {
    index.record(filename)
}

func runNoteIndexTests() {
    Check.suite("Note index") {

        Check.test("a note re-reads when iCloud finishes downloading it") {
            // The v0.6.3 bug. A dataless file reports its real size and its real mtime, so
            // materialising it moves neither half of the old size-and-mtime cache key: a note
            // indexed mid-download stayed titleless and unsearchable until the app was restarted.
            let vault = indexVault()
            let name = "2026-09-02-1432-slides-revised.md"
            try? Data("Slides Revised\n\nfirst body line\n".utf8)
                .write(to: vault.appendingPathComponent(name))

            let index = NoteIndex()
            _ = try? index.refresh(vault: vault, availabilityOf: stagedAvailability(evicted: [name]))
            Check.equal(row(index, name)?.availability, .evicted(logicalSize: 32), "staged as evicted")
            Check.equal(row(index, name)?.text == nil, true, "an evicted note has no body to search")

            // iCloud downloads it. Not one byte of the file changes.
            _ = try? index.refresh(vault: vault, availabilityOf: stagedAvailability(evicted: []))

            Check.equal(row(index, name)?.title, "Slides Revised", "the real title arrives")
            Check.equal(row(index, name)?.preview, "first body line")
            Check.equal(row(index, name)?.availability, .available)
            Check.expect(row(index, name)?.text != nil, "and the body is searchable again")
        }

        Check.test("an unchanged available note is not re-read") {
            // The early-out still has to earn its keep: 200 notes per keystroke is why it exists.
            let vault = indexVault()
            let url = vault.appendingPathComponent("2026-09-02-1432-stable.md")
            try? Data("Stable\n".utf8).write(to: url)

            var probes = 0
            let counting: (URL) -> NoteAvailability = { u in
                probes += 1
                return VaultIO.availability(of: u)
            }

            // Pinned rather than read back: the filesystem stores nanoseconds and `setAttributes`
            // rounds, so restoring an mtime the OS chose does not reproduce it.
            let frozen = Date(timeIntervalSince1970: 1_788_000_000)
            try? FileManager.default.setAttributes([.modificationDate: frozen], ofItemAtPath: url.path)

            let index = NoteIndex()
            _ = try? index.refresh(vault: vault, availabilityOf: counting)
            // Swap in bytes the index must not notice: same length, same mtime, so a re-read would
            // show up as a changed title.
            try? Data("Edited\n".utf8).write(to: url)
            try? FileManager.default.setAttributes([.modificationDate: frozen], ofItemAtPath: url.path)

            _ = try? index.refresh(vault: vault, availabilityOf: counting)

            Check.equal(row(index, "2026-09-02-1432-stable.md")?.title, "Stable", "cached, not re-read")
            Check.equal(probes, 2, "one availability stat per note per refresh, and no file read")
        }

        Check.test("an evicted note we have never read is titled from its filename") {
            // Better a name the user chose than a column of identical "Untitled" rows on a mac that
            // is syncing the vault for the first time.
            let vault = indexVault()
            let name = "2026-09-02-1432-slides-revised.md"
            try? Data("Slides Revised\n".utf8).write(to: vault.appendingPathComponent(name))

            let index = NoteIndex()
            _ = try? index.refresh(vault: vault, availabilityOf: stagedAvailability(evicted: [name]))

            Check.equal(row(index, name)?.title, "Slides revised")
            Check.equal(row(index, name)?.preview, "", "there is no body to preview, and none is invented")
        }

        Check.test("text read before an eviction outlives it") {
            // Decision 13's existing promise, kept: a note read this session stays searchable even
            // after iCloud takes its bytes back.
            let vault = indexVault()
            let name = "2026-09-02-1432-notes.md"
            try? Data("Real Title\n\nbody text\n".utf8).write(to: vault.appendingPathComponent(name))

            let index = NoteIndex()
            _ = try? index.refresh(vault: vault, availabilityOf: stagedAvailability(evicted: []))
            _ = try? index.refresh(vault: vault, availabilityOf: stagedAvailability(evicted: [name]))

            Check.equal(row(index, name)?.title, "Real Title", "the title survives the eviction")
            Check.expect(row(index, name)?.text != nil, "and so does the body")
        }

        Check.test("CJK body snippets budget lead and trail by display width (213)") {
            let lead = String(repeating: "甲", count: 30)
            let trail = String(repeating: "乙", count: 40)
            let record = NoteRecord(
                filename: "2026-11-28-1000-cjk.md",
                modified: Date(),
                title: "笔记",
                preview: "",
                text: "笔记\n\n\(lead)目标词\(trail)\n"
            )
            let hit = NoteSearch.match(record: record, query: "目标词")
            Check.expect(hit?.snippet != nil, "Chinese body phrase matches")
            if let m = hit?.snippet {
                Check.equal(m.hit, "目标词")
                // 24-column budget / 2 columns per CJK char = 12 leading chars (+ leading ellipsis).
                Check.equal(m.pre, "…" + String(repeating: "甲", count: 12), "CJK lead fits in 24 columns")
                Check.equal(m.post, String(repeating: "乙", count: 24) + "…", "CJK trail fits in 48 columns")
            }

            // Latin snippets keep the full 24/48 narrow character budget unchanged.
            let latin = NoteRecord(
                filename: "2026-11-28-1001-en.md",
                modified: Date(),
                title: "English",
                preview: "",
                text: "English\n\n" + String(repeating: "a", count: 40) + "target" + String(repeating: "b", count: 60) + "\n"
            )
            let latinHit = NoteSearch.match(record: latin, query: "target")
            Check.equal(latinHit?.snippet?.pre, "…" + String(repeating: "a", count: 24))
            Check.equal(latinHit?.snippet?.post, String(repeating: "b", count: 48) + "…")
        }

        Check.test("a title match says which letters matched (249)") {
            func lit(_ title: String, _ query: String) -> [String] {
                let hits = NoteSearch.titleHits(in: title, query: query) ?? []
                return stride(from: 0, to: hits.count, by: 2).map {
                    (title as NSString).substring(with: NSRange(location: hits[$0], length: hits[$0 + 1] - hits[$0]))
                }
            }
            Check.equal(lit("new notes", "note"), ["note"], "the word as typed, not the n of new")
            Check.equal(lit("Weekly notes", "wknotes"), ["W", "k", "notes"])
            Check.equal(lit("Weekly notes", "weekly note"), ["Weekly note"])
            Check.equal(lit("📝 Café plan", "plan"), ["plan"], "offsets are UTF-16")
            Check.equal(lit("📝 a b", "ab"), ["a", "b"], "in a loose match too")
            Check.equal(lit("冬天的雪", "雪"), ["雪"])
            Check.equal(lit("Groceries", "milk"), [], "no match, nothing lit")
            Check.equal(NoteSearch.titleHits(in: "\u{0130}x y", query: "xy") == nil, false, "one letter stays one letter")
        }

        Check.test("fast matcher matches the original reference algorithm across ASCII, CJK, and Unicode (224)") {
            // Exact copy of pre-224 Character-array matcher as an independent differential oracle.
            func refDisplayWidth(_ c: Character) -> Int {
                guard let scalar = c.unicodeScalars.first else { return 1 }
                let v = scalar.value
                if (0x1100...0x115F).contains(v) || (0x2E80...0x303E).contains(v) ||
                   (0x3041...0x33FF).contains(v) || (0x3400...0x4DBF).contains(v) ||
                   (0x4E00...0x9FFF).contains(v) || (0xAC00...0xD7A3).contains(v) ||
                   (0xF900...0xFAFF).contains(v) || (0xFE10...0xFE6F).contains(v) ||
                   (0xFF01...0xFF60).contains(v) || (0xFFE0...0xFFE6).contains(v) ||
                   (0x20000...0x2FFFD).contains(v) || (0x30000...0x3FFFD).contains(v) {
                    return 2
                }
                return 1
            }
            func refCollapse(_ s: String) -> String {
                var out = ""
                var last = false
                for c in s {
                    if c.isWhitespace {
                        if !last { out.append(" ") }
                        last = true
                    } else {
                        out.append(c)
                        last = false
                    }
                }
                return out
            }
            func refBody(_ text: String, _ query: String) -> NoteSearch.Hit? {
                let needle = query.lowercased()
                guard !needle.isEmpty else { return nil }
                let chars = Array(text)
                let lower = Array(text.lowercased())
                guard lower.count == chars.count else { return nil }
                let pat = Array(needle)
                guard pat.count <= chars.count else { return nil }
                var start: Int?
                for i in 0...(chars.count - pat.count) {
                    if Array(lower[i..<(i + pat.count)]) == pat { start = i; break }
                }
                guard let start else { return nil }
                let end = start + pat.count
                var preStart = start; var lw = 0
                while preStart > 0 {
                    let w = refDisplayWidth(chars[preStart - 1])
                    if lw + w > 24 { break }
                    lw += w; preStart -= 1
                }
                var postEnd = end; var tw = 0
                while postEnd < chars.count {
                    let w = refDisplayWidth(chars[postEnd])
                    if tw + w > 48 { break }
                    tw += w; postEnd += 1
                }
                var pre = refCollapse(String(chars[preStart..<start]))
                var post = refCollapse(String(chars[end..<postEnd]))
                if preStart > 0 { pre = "…" + pre }
                if postEnd < chars.count { post += "…" }
                return NoteSearch.Hit(
                    score: max(1, 200 - start / 20),
                    snippet: SwitcherRow.Match(pre: pre, hit: String(chars[start..<end]), post: post)
                )
            }

            let corpus: [(String, String, String)] = [
                ("ascii exact", "Hello World\n\nSome QuasarXY token inside.\n", "quasarxy"),
                ("ascii miss", "Hello World\n\nNothing to see here — em dash.\n", "absentxyz"),
                ("ascii upper query", "Title\n\nMixedCaseNeedle here", "NEEDLE"),
                ("crlf boundary", "Title\r\n\r\nline1\r\nline2", "line2"),
                ("crlf split guard", "Title\r\nbody", "\nbody"),
                ("cjk 1-char hit", "Note — 1\n\n冬天的雪很美。\n", "雪"),
                ("cjk 2-char hit", "Note — 2\n\n明天去東京旅行。\n", "東京"),
                ("cjk miss", "Note — 3\n\n普通中文内容。\n", "京都"),
                ("compat ideograph", "Note\n\n漢字 豈 測試", "豈"),
                ("accent precomposed vs decomposed", "Note\n\nVisit Cafe\u{0301} tomorrow", "café"),
                ("accent decomposed query", "Note\n\nVisit Café tomorrow", "cafe\u{0301}"),
                ("combining non-match", "Note\n\nOnly Cafe\u{0301} here, no plain", "cafe"),
                ("combining then real match", "Note\n\nCafe\u{0301} and later plain Cafe!", "cafe"),
                ("kana dakuten canonical", "Note\n\nか\u{3099}っこう", "がっこう"),
                ("hangul", "Note\n\n서울 대한민국 테스트", "대한"),
                ("kelvin sign", "Note\n\n300 \u{212A}elvin", "kelvin"),
                ("german eszett no ss expand", "Note\n\nGroße Straße", "strasse"),
                ("german eszett direct", "Note\n\nGroße Straße", "straße"),
                ("emoji surrounding", "Note\n\n👨‍👩‍👧‍👦 family target 🚀 end", "target"),
                ("past 4000 chars floor", "Note\n\n" + String(repeating: "z", count: 4500) + "deephit", "deephit"),
                ("hit at byte 0", "needle right at start", "NEEDLE"),
                ("hit at very end", "leading text ends with tail", "TAIL"),
                ("query longer than body", "short", "muchlongerquery"),
                ("punctuation", "Note\n\nfoo.bar/baz?x=1&y=2", "bar/baz?x=1"),
            ]

            for (label, text, query) in corpus {
                let rec = NoteRecord(
                    filename: "0000.md",
                    modified: Date(),
                    title: "QQQQ",
                    preview: "",
                    text: text
                )
                let got = NoteSearch.match(record: rec, query: query)
                let want = refBody(text, query)
                Check.equal(got, want, "differential mismatch on [\(label)] query='\(query)'")
            }

            // Fuzzy title/filename matching agrees across ASCII, em-dash, Kelvin, and CJK.
            Check.expect(NoteSearch.fuzzyScore(candidate: "Weekly — Notes", query: "wknotes") != nil)
            Check.expect(NoteSearch.fuzzyScore(candidate: "300 \u{212A}elvin", query: "kel") != nil)
            Check.expect(NoteSearch.fuzzyScore(candidate: "冬天的雪", query: "雪") != nil)
            Check.equal(NoteSearch.fuzzyScore(candidate: "冬天的雨", query: "雪"), nil)
            Check.expect(NoteSearch.fuzzyScore(candidate: "漢字 豈 測試", query: "豈") != nil)

            // Bounded title (200 chars) keeps text past char 200 searchable via body search.
            let longFirstLine = String(repeating: "x", count: 240) + " hiddenTailToken\n"
            let summary = MarkdownDocument.summary(of: longFirstLine)
            Check.equal(summary.title.count, 200)
            let rec = NoteRecord(
                filename: "2026-12-06-1000-long.md",
                modified: Date(),
                title: summary.title,
                preview: summary.preview,
                text: longFirstLine
            )
            let hit = NoteSearch.match(record: rec, query: "hiddenTailToken")
            Check.expect(hit != nil, "text past 200-char title cap stays searchable via body")
            Check.equal(hit?.snippet?.hit, "hiddenTailToken")
        }

        Check.test("paged queries freeze empty-query order, cap search at 100, and keep totalMatches exact (225)") {
            let index = NoteIndex()
            let base = Date(timeIntervalSince1970: 1_788_000_000)
            var state = AppState()
            for i in 0..<250 {
                let name = String(format: "2026-08-%02d-%04d-note-%03d.md", (i % 28) + 1, i, i)
                index.update(
                    filename: name,
                    text: "# Shared Heading \(i)\n\ncommonbody token \(i)\n",
                    modified: base.addingTimeInterval(Double(i) * 60)
                )
                if i == 5 || i == 120 {
                    state.notes[name] = NoteState(lastOpened: base.addingTimeInterval(Double(i) * 120), isPinned: true)
                }
            }

            let now = base.addingTimeInterval(250 * 60 + 3600)
            for order in Settings.NoteOrder.allCases {
                let unpaginated = index.rows(query: "", state: state, current: nil, order: order, now: now)
                let p0 = index.beginQuery(query: "", generation: 1, state: state, current: nil, order: order, pageSize: 100, now: now)
                let p1 = index.nextPage(generation: 1, offset: 100, pageSize: 100)
                let p2 = index.nextPage(generation: 1, offset: 200, pageSize: 100)
                let p3 = index.nextPage(generation: 1, offset: 250, pageSize: 100)

                Check.equal(p0?.rows.count, 100)
                Check.equal(p0?.totalMatches, 250)
                Check.equal(p0?.totalNotes, 250)
                Check.equal(p0?.hasMore, true)
                Check.equal(p1?.rows.count, 100)
                Check.equal(p1?.hasMore, true)
                Check.equal(p2?.rows.count, 50)
                Check.equal(p2?.hasMore, false)
                Check.equal(p3, nil, "past-the-end page returns nil")
                Check.equal(index.nextPage(generation: 99, offset: 100), nil, "stale generation rejected")

                let combined = (p0?.rows ?? []) + (p1?.rows ?? []) + (p2?.rows ?? [])
                Check.equal(combined, unpaginated, "paged concatenation matches full order for \(order.rawValue)")
            }

            // Non-empty query caps at 100 rows while preserving exact totalMatches = 250.
            let qPage = index.beginQuery(query: "commonbody", generation: 2, state: state, current: nil, pageSize: 100, now: now)
            Check.equal(qPage?.rows.count, 100)
            Check.equal(qPage?.totalMatches, 250)
            Check.equal(qPage?.totalNotes, 250)
            Check.equal(qPage?.hasMore, false)
            Check.equal(index.nextPage(generation: 2, offset: 100), nil, "non-empty query does not page past cap")

            // Cooperative cancellation aborts immediately.
            let cancelled = index.beginQuery(query: "commonbody", generation: 3, state: state, current: nil, shouldCancel: { true })
            Check.equal(cancelled, nil)
        }
    }
}
