// A tab that's being dragged. Radian moves the others out of its way, and lets it go between any two. On top of that,
// it goes into a tree when it's held over the middle of a tab, and how far it is to the right says how deep it goes
// between two others.
import AppKit

final class TreeDrag {
    let tabs: Set<UUID>
    var isDropped: Bool { place != nil }
    private unowned let view: NSView
    private unowned let list: Trees.List
    private let start: NSPoint
    private let depth: Int
    /// Where Radian thinks the pointer is up and down, while it's over the middle of a tab.
    private var between: CGFloat
    private var isInside = true
    private var target: UUID?
    private var level: Int
    private let mark = CALayer()
    private var opening: DispatchWorkItem?
    /// Set once it's let go.
    private var place: (parent: UUID?, next: UUID?)?

    init(_ tabs: [UUID], from start: NSPoint, in view: NSView, _ list: Trees.List) {
        self.tabs = Set(tabs)
        (self.view, self.list, self.start, between) = (view, list, start, start.y)
        depth = list.tabs.firstIndex(of: tabs[0]).map { list.shape.depths[$0] } ?? 0
        level = depth
        mark.cornerCurve = .continuous
        mark.opacity = 0
        view.layer?.insertSublayer(mark, at: 0)
        RTTabsChanged(view)
    }

    func end() {
        opening?.cancel()
        mark.removeFromSuperlayer()
    }

    // MARK: Where it goes

    /// The tabs that others can go next to, from the top.
    private var shown: [(tab: UUID, depth: Int, frame: NSRect)] {
        list.tabs.enumerated().compactMap { index, tab in
            guard !tabs.contains(tab), index < list.shape.hiddenIn.count, list.shape.hiddenIn[index] == nil, let row = list.rows[tab] else { return nil }
            return (tab, list.shape.depths[index], RTTabFrame(row))
        }.sorted { $0.frame.minY < $1.frame.minY }
    }

    /// The room Radian keeps for it.
    private var gap: NSRect? { list.tabs.first(where: tabs.contains).flatMap { list.rows[$0] }.map(RTTabFrame) }

    func move(to point: NSPoint, isUp: Bool) -> NSPoint {
        guard place == nil, let gap else { return NSPoint(x: point.x, y: between) }
        let shown = shown
        let top = min(gap.minY, shown.first?.frame.minY ?? gap.minY)
        isInside = view.bounds.minX...view.bounds.maxX ~= point.x && point.y > top - gap.height / 2
        let over = isInside ? shown.first { $0.frame.minY + $0.frame.height * 0.25 ..< $0.frame.maxY - $0.frame.height * 0.25 ~= point.y } : nil
        if over?.tab != target {
            target = over?.tab
            opening?.cancel()
            if let over, Trees.forest.isClosed(over.tab) { openSoon(over.tab) }
        }
        if over == nil { between = point.y }
        let above = shown.last { $0.frame.midY < gap.midY }, below = shown.first { $0.frame.midY > gap.midY }
        let least = below?.depth ?? 0, most = max(least, above?.depth ?? 0)
        level = max(least, min(most, depth + Int(((point.x - start.x) / Trees.step).rounded())))
        if isUp { drop(between: above?.tab, below?.tab, shown, gap: gap) } else { show(over?.frame, gap: gap) }
        return NSPoint(x: point.x, y: between)
    }

    /// Like folders in Finder, a closed tree opens when something is held over it.
    private func openSoon(_ tab: UUID) {
        let open = DispatchWorkItem { [weak self] in
            guard let self, target == tab else { return }
            Trees.set(tab, closed: false, in: view)
        }
        opening = open
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: open)
    }

    /// Lights up the tab it goes into, or its own place when that's in a tree.
    private func show(_ over: NSRect?, gap: NSRect) {
        let inset = level > 0 ? Trees.inset(level, in: view) : 0
        let frame = (over ?? NSRect(x: gap.minX + inset, y: gap.minY, width: gap.width - inset, height: gap.height)).insetBy(dx: 0, dy: 2)
        let dark = view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        CATransaction.begin()
        CATransaction.setAnimationDuration(mark.opacity == 0 ? 0 : 0.14)
        mark.frame = frame
        mark.cornerRadius = 10
        mark.backgroundColor = NSColor(white: dark ? 1 : 0, alpha: over == nil ? 0.05 : 0.13).cgColor
        CATransaction.commit()
        mark.opacity = isInside && (over != nil || level > 0) ? 1 : 0
    }

    // MARK: Dropping

    private func drop(between above: UUID?, _ below: UUID?, _ shown: [(tab: UUID, depth: Int, frame: NSRect)], gap: NSRect) {
        guard isInside else { return }
        guard let target, let index = shown.firstIndex(where: { $0.tab == target }) else {
            let index = shown.firstIndex { $0.tab == above }
            place = (level == 0 ? nil : index.flatMap { shown[...$0].last { $0.depth == level - 1 }?.tab }, below)
            return
        }
        // It goes below the others in the tree. For Radian that's where the pointer already was.
        let last = shown[index...].dropFirst().prefix { $0.depth > shown[index].depth }.last ?? shown[index]
        between = last.frame.maxY + (gap.minY < last.frame.minY ? -2 : 2)
        place = (target, nil)
    }

    /// Radian has put it down.
    func finish() {
        guard let place, let sidebar = Trees.sidebar(of: view), let order = TabOrder(sidebar) else { return }
        let ids = order.ids
        guard tabs.isSubset(of: ids) else { return }
        // Its own tree comes along.
        let moved = list.tabs.filter { tab in tabs.contains(tab) || tabs.contains { Trees.forest.isTab(tab, in: $0) } }
        var rest = list.tabs.filter { !moved.contains($0) }
        for tab in moved where tabs.contains(tab) && !tabs.contains(where: { Trees.forest.isTab(tab, in: $0) }) { Trees.forest.setParent(of: tab, to: place.parent) }
        var index = place.next.flatMap(rest.firstIndex(of:)) ?? rest.count
        if let target, let parent = rest.firstIndex(of: target) {
            index = parent + 1 + Trees.forest.size(of: parent, in: rest)
            Trees.forest.setClosed(target, false)
        }
        rest.insert(contentsOf: moved, at: index)
        // The places the list's tabs have among those of other spaces.
        var following = rest.makeIterator()
        let mine = Set(rest)
        Trees.write(ids.map { mine.contains($0) ? following.next()! : $0 }, to: order, in: view.window)
    }
}
