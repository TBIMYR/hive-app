import Foundation

/// Sections of the "List" view: one per project (`groupKey`), the most urgent first.
public enum ProjectSections {
    public struct Section<T> {
        public let key: String
        /// in input order
        public let items: [T]
        public let needsYou: Int
        public let working: Int
    }

    /// `sortedItems`: already in the overview's order. A section's place is set by its most urgent member
    /// (needs you before working before the rest); equal ones keep the order of their first member.
    public static func split<T>(_ sortedItems: [T], key: (T) -> String, rank: (T) -> Int) -> [Section<T>] {
        var order: [String] = []
        var byKey: [String: [T]] = [:]
        for it in sortedItems {
            let k = key(it)
            if byKey[k] == nil { order.append(k) }
            byKey[k, default: []].append(it)
        }
        let sections = order.map { k in
            let items = byKey[k]!
            return Section(key: k, items: items, needsYou: items.filter { rank($0) == 0 }.count,
                           working: items.filter { rank($0) == 1 }.count)
        }
        func best(_ s: Section<T>) -> Int { s.items.map(rank).min() ?? 3 }
        return sections.enumerated().sorted { a, b in
            let (ra, rb) = (best(a.element), best(b.element))
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
    }
}
