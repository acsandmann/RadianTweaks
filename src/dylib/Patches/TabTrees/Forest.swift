// Which tab was opened from which, and which trees are closed. Radian's own list stays the order they're in: a tab is
// always followed by the ones in its tree.
import Foundation

struct Forest {
    struct Node: Codable {
        var parent: UUID?
        var isClosed = false
        /// The last day it was in a window, to forget it some time after that.
        var day = 0
    }

    private(set) var nodes: [UUID: Node] = [:]
    private(set) var changes = 0

    func parent(of tab: UUID) -> UUID? { nodes[tab]?.parent }
    func isClosed(_ tab: UUID) -> Bool { nodes[tab]?.isClosed ?? false }

    mutating func setParent(of tab: UUID, to parent: UUID?) {
        guard nodes[tab]?.parent != parent, parent != tab else { return }
        change(tab) { $0.parent = parent }
    }

    mutating func setClosed(_ tab: UUID, _ closed: Bool) {
        if isClosed(tab) != closed { change(tab) { $0.isClosed = closed } }
    }

    /// Ones that are on their own aren't kept.
    private mutating func change(_ tab: UUID, _ change: (inout Node) -> Void) {
        var node = nodes[tab] ?? Node(day: Self.today)
        change(&node)
        nodes[tab] = node.parent == nil && !node.isClosed ? nil : node
        changes += 1
    }

    /// If it's anywhere in the other one's tree.
    func isTab(_ tab: UUID, in tree: UUID) -> Bool {
        var next = parent(of: tab), steps = 0
        while let tab = next, steps < 1000 {
            if tab == tree { return true }
            next = parent(of: tab)
            steps += 1
        }
        return false
    }

    /// A list of tabs, with how deep each is.
    struct Shape {
        var depths: [Int] = []
        var hasTree: [Bool] = []
        /// The closed tab that each is out of sight in.
        var hiddenIn: [UUID?] = []
    }

    /// Makes the trees agree with the order the tabs are in, which other things than trees can change too. A tab that
    /// isn't below its parent anymore goes in the tree it's in the middle of, if any.
    mutating func shape(_ tabs: [UUID], alsoClosed: Set<UUID> = []) -> Shape {
        var shape = Shape(), above: [(tab: UUID, hides: UUID?)] = []  // the tabs whose trees we're in
        shape.depths.reserveCapacity(tabs.count)
        shape.hasTree = Array(repeating: false, count: tabs.count)
        shape.hiddenIn.reserveCapacity(tabs.count)
        for (index, tab) in tabs.enumerated() {
            func level(_ tab: UUID?) -> Int? { tab.flatMap { tab in above.lastIndex { $0.tab == tab } } }
            var mine = level(parent(of: tab))
            // The one it was in can have moved into another tree without it.
            if mine == nil, let old = parent(of: tab) { mine = level(parent(of: old)) }
            if index + 1 < tabs.count, let next = level(parent(of: tabs[index + 1])), next > mine ?? -1 { mine = next }
            above.removeSubrange((mine.map { $0 + 1 } ?? 0)...)
            setParent(of: tab, to: above.last?.tab)
            if index > 0, above.last?.tab == tabs[index - 1] { shape.hasTree[index - 1] = true }
            let hidden = above.last?.hides
            shape.depths.append(above.count)
            shape.hiddenIn.append(hidden)
            above.append((tab, hidden ?? (isClosed(tab) || alsoClosed.contains(tab) ? tab : nil)))
        }
        // Once it's alone, a tab that gets a new tree starts with it open.
        for (index, tab) in tabs.enumerated() where !shape.hasTree[index] { setClosed(tab, false) }
        return shape
    }

    /// How many tabs right after this one are in its tree.
    func size(of index: Int, in tabs: [UUID]) -> Int {
        tabs[(index + 1)...].prefix { isTab($0, in: tabs[index]) }.count
    }

    /// Something happened to one tab only: what was in its tree goes up a level, or below the first of them.
    mutating func remove(_ tab: UUID, from tabs: [UUID], firstTakesOver: Bool) {
        let children = tabs.filter { parent(of: $0) == tab }, up = parent(of: tab)
        for (index, child) in children.enumerated() { setParent(of: child, to: firstTakesOver && index > 0 ? children[0] : up) }
        if firstTakesOver, let first = children.first { setClosed(first, isClosed(tab)) }
        setClosed(tab, false)
    }

    // MARK: Saving

    private static var today: Int { Int(Date().timeIntervalSince1970 / 86400) }

    mutating func saw(_ tabs: [UUID]) {
        let today = Self.today
        for tab in tabs where nodes[tab].map({ $0.day != today }) == true {
            nodes[tab]!.day = today
            changes += 1
        }
    }

    init() {}

    init(from file: URL) {
        guard let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode([String: Node].self, from: data) else { return }
        let old = (saved.values.map(\.day).max() ?? 0) - 30  // of use
        for (tab, node) in saved where node.day > old { if let tab = UUID(uuidString: tab) { nodes[tab] = node } }
    }

    /// Without the ones in private windows.
    func save(to file: URL, without secret: Set<UUID>) {
        let saved = Dictionary(uniqueKeysWithValues: nodes.filter { !secret.contains($0.key) }.map { ($0.key.uuidString, $0.value) })
        try? JSONEncoder().encode(saved).write(to: file, options: .atomic)
    }
}
