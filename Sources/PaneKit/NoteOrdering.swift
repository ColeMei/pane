import Foundation

/// How the ⌘P switcher orders and labels notes.
///
/// The design's hard problem is the switcher at 200 notes, and its answer is landmarks: pins float
/// to the top, everything else falls into recency bands you can scroll past without reading. Below a
/// handful of notes the bands are noise, so they disappear entirely.
public enum NoteOrdering {

    /// Group headers start appearing at this many notes. Under it, the switcher is one flat
    /// recency-ordered list — headers over a four-row list are chrome pretending to be structure.
    public static let groupingThreshold = 8

    // MARK: - What "recent" means

    /// The one timestamp a switcher row is sorted by, banded by, and labelled with.
    ///
    /// Decision 104. The mode picks *which* clock, and then that clock does all three jobs — which
    /// is decision 45's rule ("one value for sorting and display") holding per mode rather than
    /// being given up: sorting by one value and printing another is what produces a row sitting
    /// under "Today" with "Jul 30" beside it.
    ///
    /// `.created` falls back to the mtime for a file the user named by hand, because such a file has
    /// no creation time Pane can read without trusting `.creationDate` through a sync round trip.
    public static func activity(
        _ order: Settings.NoteOrder,
        filename: String,
        modified: Date,
        lastOpened: Date?,
        timeZone: TimeZone = .current
    ) -> Date {
        switch order {
        case .modified:
            return modified
        case .opened:
            guard let lastOpened else { return modified }
            return max(modified, lastOpened)
        case .created:
            return NoteFilename.creationDate(from: filename, timeZone: timeZone) ?? modified
        }
    }

    // MARK: - Bands

    public enum Band: Equatable, Hashable, Sendable {
        case pinned
        case today
        case yesterday
        case thisWeek
        /// A calendar month in the current year: "July".
        case month(year: Int, month: Int)
        /// Anything older, labelled with the year: "July 2025".
        case olderMonth(year: Int, month: Int)

        /// Sort key. Pinned first, then most recent band first.
        public var rank: Int {
            switch self {
            case .pinned: return 0
            case .today: return 1
            case .yesterday: return 2
            case .thisWeek: return 3
            case .month(let y, let m): return 4 + (9999 - y) * 12 + (12 - m)
            case .olderMonth(let y, let m): return 4 + (9999 - y) * 12 + (12 - m)
            }
        }
    }

    /// The band a note belongs to.
    public static func band(
        modified: Date,
        isPinned: Bool,
        now: Date,
        calendar: Calendar = .current
    ) -> Band {
        if isPinned { return .pinned }

        if calendar.isDate(modified, inSameDayAs: now) { return .today }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(modified, inSameDayAs: yesterday) {
            return .yesterday
        }

        // "This week" is the six days before yesterday — a rolling window, not a calendar week, so
        // the band does not empty itself every Monday morning.
        if let weekAgo = calendar.date(byAdding: .day, value: -7, to: calendar.startOfDay(for: now)),
           modified >= weekAgo {
            return .thisWeek
        }

        let c = calendar.dateComponents([.year, .month], from: modified)
        let nowYear = calendar.component(.year, from: now)
        let y = c.year ?? nowYear
        let m = c.month ?? 1
        return y == nowYear ? .month(year: y, month: m) : .olderMonth(year: y, month: m)
    }

    public static func label(
        for band: Band,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        switch band {
        case .pinned: return "Pinned"
        case .today: return "Today"
        case .yesterday: return "Yesterday"
        case .thisWeek: return "This week"
        case .month(_, let m):
            return monthName(m, calendar: calendar, locale: locale)
        case .olderMonth(let y, let m):
            return "\(monthName(m, calendar: calendar, locale: locale)) \(y)"
        }
    }

    private static func monthName(_ month: Int, calendar: Calendar, locale: Locale) -> String {
        var cal = calendar
        cal.locale = locale
        let names = cal.monthSymbols
        guard month >= 1, month <= names.count else { return "" }
        return names[month - 1]
    }

    /// Precomputed calendar boundaries and localised symbols for formatting a batch of switcher
    /// rows without re-deriving `startOfDay`, `weekAgo`, or symbol tables per row (224).
    public struct FormatContext: Sendable {
        public let now: Date
        public let calendar: Calendar
        public let locale: Locale
        let startOfToday: Date
        let startOfTomorrow: Date
        let startOfYesterday: Date?
        let weekAgo: Date?
        let nowYear: Int
        let monthSymbols: [String]
        let shortWeekdaySymbols: [String]

        public init(now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) {
            self.now = now
            self.calendar = calendar
            self.locale = locale
            let todayStart = calendar.startOfDay(for: now)
            self.startOfToday = todayStart
            self.startOfTomorrow = calendar.date(byAdding: .day, value: 1, to: todayStart) ?? todayStart.addingTimeInterval(86_400)
            self.startOfYesterday = calendar.date(byAdding: .day, value: -1, to: todayStart)
            self.weekAgo = calendar.date(byAdding: .day, value: -7, to: todayStart)
            self.nowYear = calendar.component(.year, from: now)
            var locCal = calendar
            locCal.locale = locale
            self.monthSymbols = locCal.monthSymbols
            self.shortWeekdaySymbols = locCal.shortWeekdaySymbols
        }

        public func band(modified: Date, isPinned: Bool) -> Band {
            if isPinned { return .pinned }
            if modified >= startOfToday && modified < startOfTomorrow { return .today }
            if let yesterday = startOfYesterday, modified >= yesterday && modified < startOfToday {
                return .yesterday
            }
            if let weekAgo, modified >= weekAgo && modified < startOfToday {
                return .thisWeek
            }
            // Fallback for future dates outside today/tomorrow (clock skew).
            if modified >= startOfTomorrow {
                if calendar.isDate(modified, inSameDayAs: now) { return .today }
                if let weekAgo, modified >= weekAgo { return .thisWeek }
            }
            let c = calendar.dateComponents([.year, .month], from: modified)
            let y = c.year ?? nowYear
            let m = c.month ?? 1
            return y == nowYear ? .month(year: y, month: m) : .olderMonth(year: y, month: m)
        }

        public func label(for band: Band) -> String {
            switch band {
            case .pinned: return "Pinned"
            case .today: return "Today"
            case .yesterday: return "Yesterday"
            case .thisWeek: return "This week"
            case .month(_, let m):
                return (m >= 1 && m <= monthSymbols.count) ? monthSymbols[m - 1] : ""
            case .olderMonth(let y, let m):
                let name = (m >= 1 && m <= monthSymbols.count) ? monthSymbols[m - 1] : ""
                return "\(name) \(y)"
            }
        }

        public func relativeTime(_ date: Date) -> String {
            let seconds = now.timeIntervalSince(date)
            if seconds < 60 { return "now" }

            if date >= startOfToday && date < startOfTomorrow {
                let minutes = Int(seconds / 60)
                if minutes < 60 { return "\(minutes)m" }
                return "\(minutes / 60)h"
            }

            if let weekAgo, date >= weekAgo {
                let weekday = calendar.component(.weekday, from: date)
                if weekday >= 1, weekday <= shortWeekdaySymbols.count {
                    return shortWeekdaySymbols[weekday - 1]
                }
            }

            let sameYear = calendar.component(.year, from: date) == nowYear
            return NoteOrdering.formatCachedDate(
                date, sameYear: sameYear, calendar: calendar, locale: locale
            )
        }
    }

    private struct FormatterKey: Hashable, Sendable {
        let localeID: String
        let calendarID: Calendar.Identifier
        let timeZoneID: String
        let sameYear: Bool
    }

    /// Reuses configured `DateFormatter` instances across rows instead of constructing and setting
    /// a localized template per row (2.07 s across 10k rows in Step 0 baseline) (224).
    private final class FormatterCache: @unchecked Sendable {
        private let lock = NSLock()
        private var cache: [FormatterKey: DateFormatter] = [:]

        func format(
            _ date: Date, sameYear: Bool, calendar: Calendar, locale: Locale
        ) -> String {
            let key = FormatterKey(
                localeID: locale.identifier,
                calendarID: calendar.identifier,
                timeZoneID: calendar.timeZone.identifier,
                sameYear: sameYear
            )
            lock.lock()
            defer { lock.unlock() }
            if let existing = cache[key] {
                return existing.string(from: date)
            }
            if cache.count >= 32 {
                cache.removeAll(keepingCapacity: true)
            }
            let f = DateFormatter()
            f.locale = locale
            f.calendar = calendar
            f.timeZone = calendar.timeZone
            f.setLocalizedDateFormatFromTemplate(sameYear ? "MMM d" : "MMM d y")
            cache[key] = f
            return f.string(from: date)
        }
    }

    private static let formatterCache = FormatterCache()

    fileprivate static func formatCachedDate(
        _ date: Date, sameYear: Bool, calendar: Calendar, locale: Locale
    ) -> String {
        formatterCache.format(date, sameYear: sameYear, calendar: calendar, locale: locale)
    }

    // MARK: - Relative time

    /// The compact timestamp on a switcher row: `now`, `42m`, `2h`, `Wed`, `Jul 30`, `May 12, 2025`.
    ///
    /// Each band trades precision for width as the note gets older, because the question the column
    /// answers changes: for today's notes it's "how long ago", for this week's it's "which day", and
    /// beyond that it's just a date.
    public static func relativeTime(
        _ date: Date,
        now: Date,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        let seconds = now.timeIntervalSince(date)

        // Clock skew, or a file whose mtime a sync daemon set slightly in the future.
        if seconds < 60 { return "now" }

        if calendar.isDate(date, inSameDayAs: now) {
            let minutes = Int(seconds / 60)
            if minutes < 60 { return "\(minutes)m" }
            return "\(minutes / 60)h"
        }

        if let weekAgo = calendar.date(byAdding: .day, value: -7, to: calendar.startOfDay(for: now)),
           date >= weekAgo {
            var cal = calendar
            cal.locale = locale
            let weekday = cal.component(.weekday, from: date)
            let symbols = cal.shortWeekdaySymbols
            if weekday >= 1, weekday <= symbols.count { return symbols[weekday - 1] }
        }

        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        return formatCachedDate(date, sameYear: sameYear, calendar: calendar, locale: locale)
    }
}
