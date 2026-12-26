import Foundation

/// What each session did over the last hour, for the thin trace in the list rows. Hive records the kind of
/// every session on each refresh; only changes become a new segment, so the file stays small.
public struct ActivityTrace: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case needsYou, working, ready, offline

        public init(_ status: SessionStatus) {
            switch status.rank {
            case 0: self = .needsYou
            case 1: self = .working
            case 3: self = .offline
            default: self = .ready
            }
        }
    }

    public struct Segment: Codable, Equatable, Sendable {
        public let start: Date
        public let kind: Kind
    }

    /// A piece of the trace as shares of the window (0 = its start, 1 = now)
    public struct Span: Equatable, Sendable {
        public let from: Double
        public let to: Double
        public let kind: Kind
    }

    public static let window: TimeInterval = 60 * 60

    /// Session name → segments, oldest first
    public private(set) var segments: [String: [Segment]] = [:]

    public init() {}

    /// Notes the current kind of every session. A session missing from `kinds` counts as offline.
    /// Returns whether anything changed (then it is worth saving).
    @discardableResult
    public mutating func record(_ kinds: [String: Kind], at now: Date) -> Bool {
        var changed = false
        for name in Set(kinds.keys).union(segments.keys) {
            let kind = kinds[name] ?? .offline
            var list = segments[name] ?? []
            if list.last?.kind != kind {
                // a session first seen offline has nothing to show
                if !(list.isEmpty && kind == .offline) {
                    list.append(Segment(start: now, kind: kind))
                    changed = true
                }
            }
            // keep the segment the window starts in, drop the ones before it
            let cut = now.addingTimeInterval(-Self.window)
            if let i = list.lastIndex(where: { $0.start <= cut }), i > 0 {
                list.removeFirst(i)
                changed = true
            }
            // offline for the whole window: nothing left to show
            if list.count == 1, list[0].kind == .offline, list[0].start <= cut {
                list = []
                changed = true
            }
            segments[name] = list.isEmpty ? nil : list
        }
        return changed
    }

    /// The last hour in `count` equal boxes, oldest first: each box takes the kind that covers most of it
    /// (needing you wins a tie, so a short wait still shows). nil: nothing known, or offline.
    public func boxes(_ name: String, now: Date, count: Int = 12) -> [Kind?] {
        let spans = spans(name, now: now)
        let rank: [Kind: Int] = [.needsYou: 0, .working: 1, .ready: 2]
        return (0..<count).map { i in
            let a = Double(i) / Double(count), b = Double(i + 1) / Double(count)
            var cover: [Kind: Double] = [:]
            for s in spans where s.kind != .offline {
                let part = min(b, s.to) - max(a, s.from)
                if part > 0 { cover[s.kind, default: 0] += part }
            }
            return cover.max { x, y in x.value != y.value ? x.value < y.value : rank[x.key]! > rank[y.key]! }?.key
        }
    }

    /// The last hour of a session as spans; before its first segment there is nothing (not even offline).
    public func spans(_ name: String, now: Date) -> [Span] {
        guard let list = segments[name] else { return [] }
        let start = now.addingTimeInterval(-Self.window)
        func share(_ d: Date) -> Double { min(max(d.timeIntervalSince(start) / Self.window, 0), 1) }
        return list.enumerated().compactMap { i, seg in
            let end = i + 1 < list.count ? list[i + 1].start : now
            let a = share(seg.start), b = share(end)
            return b > a ? Span(from: a, to: b, kind: seg.kind) : nil
        }
    }
}
