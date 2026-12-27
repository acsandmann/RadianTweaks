// Shows the tabs of each window as trees.
import AppKit

@objc(RTTrees) final class Trees: NSObject {
    /// How far a tab in a tree is to the right of the one it's in.
    static let step: CGFloat = 14
    /// The room for the arrows, when there are any.
    static let room: CGFloat = 8
    /// What's always left of a tab in a narrow sidebar.
    static let narrowest: CGFloat = 110

    /// What a list looked like the last time.
    final class List {
        var space = 0
        var tabs: [UUID] = []
        var shape = Forest.Shape()
        var rows: [UUID: NSView] = [:]
        var selection: UUID?
        var drag: TreeDrag?
        var arrows: [UUID: TreeArrow] = [:]
        /// Going with the closed tree they were in.
        var closing: Set<UUID> = []
        var pressedAt = NSPoint.zero
    }

    static var forest = Forest()
    private static var key = 0  // a list's is gone as soon as it is
    private static var file: URL { URL(fileURLWithPath: RTSupport("tab-trees.json")) }
    private static var secret: Set<UUID> = []  // tabs of private windows
    private static var saved = 0
    private(set) static var isOn = false

    /// With this, the first tab of a tree takes the place of the one that closes.
    @objc static var firstTakesOver = false

    @objc static var isSupported: Bool { TabOrder.isSupported }

    @objc static func restore() { forest = Forest(from: file) }

    @objc static func turn(_ on: Bool) {
        isOn = on
        if on {
            RTSteerTabs { steer($0, $1) }
            return RTLookAfterTabs { look(at: $0) }
        }
        RTSteerTabs(nil)
        for view in RTViews(RTRadianTabListContent) {
            guard let list = list(view) else { continue }
            list.drag?.end()
            list.arrows.values.forEach { $0.removeFromSuperview() }
            objc_setAssociatedObject(view, &key, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        RTLookAfterTabs(nil)
    }

    static func list(_ view: NSView) -> List? { objc_getAssociatedObject(view, &key) as? List }

    static func sidebar(of list: NSView) -> NSView? { list.enclosingScrollView?.superview }

    // MARK: Looks

    private static func look(at view: NSView) {
        guard let sidebar = sidebar(of: view), let order = TabOrder(sidebar) else { return }
        var list = list(view) ?? List()
        if list.space != order.space, !list.tabs.isEmpty {
            list.arrows.values.forEach { $0.removeFromSuperview() }
            list = List()
        }
        list.space = order.space
        objc_setAssociatedObject(view, &key, list, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        var rows: [UUID: NSView] = [:]
        for row in RTTabsIn(view) { if let tab = TabOrder.tab(of: row) { rows[tab] = row } }
        let ids = order.ids
        let tabs = ids.filter { rows[$0] != nil }
        if rows.count != tabs.count {
            let known = Set(tabs)
            rows = rows.filter { known.contains($0.key) }  // some are on their way out
        }
        if tabs != list.tabs { leave(list, now: tabs, everywhere: Set(ids), order: order) }

        let lifted = tabs.filter { RTTabIsLifted(rows[$0]!) }
        if lifted.isEmpty, let drag = list.drag, !drag.isDropped {
            drag.end()
            list.drag = nil
        }
        var shape = forest.shape(tabs, alsoClosed: list.drag?.tabs ?? [])
        // The tab that's shown is never out of sight, unless its tree is closed after that.
        if order.selection != list.selection {
            list.selection = order.selection
            if let selection = order.selection, let index = tabs.firstIndex(of: selection), shape.hiddenIn[index] != nil {
                reveal(selection)
                shape = forest.shape(tabs, alsoClosed: list.drag?.tabs ?? [])
            }
        }
        hideClosing(in: list, tabs, &shape)
        if order.isPrivate { secret.formUnion(tabs) }
        forest.saw(tabs)
        (list.tabs, list.shape, list.rows) = (tabs, shape, rows)

        let hasTrees = shape.hasTree.contains(true), animated = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && view.window?.isVisible == true
        for (index, tab) in tabs.enumerated() {
            let row = rows[tab]!
            RTSetTabLook(row, hasTrees ? inset(shape.depths[index], in: view) : 0, shape.hiddenIn[index].flatMap { rows[$0] })
            showArrow(shape.hasTree[index] ? forest.isClosed(tab) : nil, on: tab, row, in: list, animated: animated)
        }
        for (tab, arrow) in list.arrows where rows[tab] == nil {
            arrow.removeFromSuperview()
            list.arrows[tab] = nil
        }
        RTSetAddTabInset(view, hasTrees ? room : 0)
        saveSoon()
    }

    /// They stay out of sight until they're gone.
    private static func hideClosing(in list: List, _ tabs: [UUID], _ shape: inout Forest.Shape) {
        list.closing.formIntersection(tabs)
        guard !list.closing.isEmpty else { return }
        let shown = tabs.indices.filter { !list.closing.contains(tabs[$0]) && shape.hiddenIn[$0] == nil }
        for (index, tab) in tabs.enumerated() where list.closing.contains(tab) {
            shape.hiddenIn[index] = (shown.last { $0 < index } ?? shown.first).map { tabs[$0] }
        }
    }

    static func inset(_ depth: Int, in list: NSView) -> CGFloat {
        min(room + CGFloat(depth) * step, max(room, list.bounds.width - 16 - narrowest))
    }

    private static func showArrow(_ closed: Bool?, on tab: UUID, _ row: NSView, in list: List, animated: Bool) {
        guard let closed else {
            list.arrows.removeValue(forKey: tab)?.removeFromSuperview()
            return
        }
        var arrow: TreeArrow! = list.arrows[tab]
        let isNew = arrow?.superview !== row
        if isNew {
            arrow?.removeFromSuperview()
            arrow = TreeArrow(frame: NSRect(x: -11, y: 0, width: TreeArrow.width, height: row.bounds.height))
            arrow.toggle = { [weak row] all in row?.superview.map { Trees.toggle(tab, all: all, in: $0) } }
            row.addSubview(arrow)
            list.arrows[tab] = arrow
        }
        arrow.set(closed: closed, animated: animated && !isNew)
        if isNew && animated { arrow.appear() }
    }

    private static func reveal(_ tab: UUID) {
        var next = forest.parent(of: tab)
        while let parent = next {
            forest.setClosed(parent, false)
            next = forest.parent(of: parent)
        }
    }

    static func toggle(_ tab: UUID, all: Bool, in view: NSView) { set(tab, closed: !forest.isClosed(tab), all: all, in: view) }

    static func set(_ tab: UUID, closed: Bool, all: Bool = false, in view: NSView) {
        guard let list = list(view) else { return }
        forest.setClosed(tab, closed)
        if all { for (index, other) in list.tabs.enumerated() where list.shape.hasTree[index] && forest.isTab(other, in: tab) { forest.setClosed(other, closed) } }
        RTArrangeTabs(view)
    }

    /// The arrow or tab at a place that Radian thinks is empty.
    @objc(hitTest:in:) static func hitTest(_ point: NSPoint, in sidebar: NSView) -> NSView? {
        guard let view = RTListIn(sidebar), let list = list(view), let superview = sidebar.superview else { return nil }
        let inList = view.convert(point, from: superview)
        guard view.visibleRect.contains(inList) else { return nil }
        for (index, tab) in list.tabs.enumerated() where list.shape.hiddenIn[index] == nil {
            guard let row = list.rows[tab], !row.isHidden, RTTabFrame(row).contains(inList), inList.x < row.frame.minX + 9 else { continue }
            if let arrow = list.arrows[tab], arrow.frame.contains(row.convert(inList, from: view)) { return arrow }
            return inList.x < row.frame.minX ? RTObject(row, "interaction") as? NSView : nil
        }
        return nil
    }

    // MARK: Closing

    /// Tabs that closed, or went to another window or space, or became pinned or saved.
    private static func leave(_ list: List, now tabs: [UUID], everywhere: Set<UUID>, order: TabOrder) {
        let still = Set(tabs), gone = list.tabs.filter { !still.contains($0) }
        // When everything goes, so does the window, and it can come back with the same tabs.
        guard !gone.isEmpty, !tabs.isEmpty else { return }
        for tab in gone where list.tabs.contains(where: { forest.parent(of: $0) == tab }) {
            let closes = forest.isClosed(tab) && !everywhere.contains(tab) && !isElsewhere(tab, than: order)
            if closes {
                // The tree looked like a single tab, so it closes like one.
                let rest = list.tabs.filter { still.contains($0) && forest.isTab($0, in: tab) }
                list.closing.formUnion(rest)
                let rows = list.rows
                DispatchQueue.main.async { closeAll(rest, rows: rows, order: order) }
                // A page can ask to stay open.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak list] in
                    guard let list, !list.closing.isDisjoint(with: rest) else { return }
                    list.closing.subtract(rest)
                    if let view = rest.lazy.compactMap({ rows[$0]?.superview }).first { RTTabsChanged(view) }
                }
            }
            forest.remove(tab, from: list.tabs, firstTakesOver: firstTakesOver)
        }
    }

    private static func isElsewhere(_ tab: UUID, than order: TabOrder) -> Bool {
        RTViews(RTRadianTabList).contains { view in TabOrder(view).map { $0.window != order.window && $0.ids.contains(tab) } ?? false }
    }

    /// The one that's showing goes last, or Radian would show each of the others for a moment.
    static func closeAll(_ tabs: [UUID], rows: [UUID: NSView], order: TabOrder) {
        for tab in tabs.reversed() where tab != order.selection { rows[tab].map(close) }
        if let selection = order.selection, tabs.contains(selection) { rows[selection].map(close) }
    }

    private static func close(_ row: NSView) {
        guard let button = RTObject(row, "closeButton") as? NSView else { return }
        _ = button.accessibilityPerformPress()
    }

    // MARK: Dragging

    /// Where Radian has to think the pointer is.
    private static func steer(_ view: NSView, _ point: NSPoint) -> NSPoint {
        guard let list = list(view), let event = NSApp.currentEvent, event.window === view.window else { return point }
        let pointer = view.convert(event.locationInWindow, from: nil)
        guard abs(pointer.x - point.x) < 1, abs(pointer.y - point.y) < 1 else { return point }  // something else
        if event.type == .leftMouseDown { list.pressedAt = point }
        if list.drag == nil, event.type == .leftMouseDragged {
            let lifted = list.tabs.filter { list.rows[$0].map(RTTabIsLifted) == true }
            if !lifted.isEmpty { list.drag = TreeDrag(lifted, from: list.pressedAt, in: view, list) }
        }
        return list.drag?.move(to: point, isUp: event.type == .leftMouseUp) ?? point
    }

    /// `drag` has Radian move a tab until it's let go.
    @objc(drag:with:) static func drag(_ input: NSView, with drag: () -> Void) {
        var view: NSView? = input
        while let current = view, list(current) == nil { view = current.superview }
        drag()
        guard isOn, let view, let list = list(view), let dragged = list.drag else { return }
        dragged.finish()
        dragged.end()
        list.drag = nil
        RTArrangeTabs(view)
    }

    @objc static var moveTab: (RadianTab, Int) -> Bool = { _, _ in false }

    /// Changes the order, in a way that Radian notices.
    static func write(_ ids: [UUID], to order: TabOrder, in window: NSWindow?) {
        guard ids != order.ids else { return }
        order.ids = ids
        // One tab is put next to where it goes, and Radian moves it there itself.
        guard ids.count > 1, let window, let tab = BrowserWindow.all().first(where: { $0.window === window })?.tabs.first(where: { $0.bridge != nil }),
              let index = ids.firstIndex(where: { "tab-" + $0.uuidString.lowercased() == tab.identifier }) else { return }
        var almost = ids
        almost.swapAt(index, index > 0 ? index - 1 : 1)
        order.ids = almost
        _ = moveTab(tab, index)
        if order.ids != ids { order.ids = ids }
    }

    // MARK: Opening

    /// `open` makes Radian open tabs from this session's tab. They go below the others in its tree.
    @objc(openFrom:with:) static func open(from session: NSObject, with open: () -> Void) {
        guard isOn, let opener = TabOrder.tab(ofSession: session), let order = RTViews(RTRadianTabList).lazy.compactMap(TabOrder.init).first(where: { $0.ids.contains(opener) }) else { return open() }
        let before = Set(order.ids)
        open()
        var ids = order.ids
        for tab in ids.filter({ !before.contains($0) }) {
            forest.setParent(of: tab, to: opener)
            ids.removeAll { $0 == tab }
            let index = ids.firstIndex(of: opener)!
            ids.insert(tab, at: index + 1 + forest.size(of: index, in: ids))
        }
        if ids != order.ids { order.ids = ids }
    }

    // MARK: Tests

    /// Puts each window's tabs in a tree: the last one is in a closed one that's in the first.
    @objc static func plant() {
        for sidebar in RTViews(RTRadianTabList) {
            guard let view = RTListIn(sidebar), let order = TabOrder(sidebar) else { continue }
            let rows = Set(RTTabsIn(view).compactMap(TabOrder.tab)), tabs = order.ids.filter(rows.contains)
            guard tabs.count > 3 else { continue }
            for (tab, parent) in zip(tabs[1...], [tabs[0]] + tabs[2...].map { _ in tabs[1] }) { forest.setParent(of: tab, to: parent) }
            forest.setClosed(tabs[1], true)
        }
    }

    @objc static var hasTrees: Bool { forest.nodes.values.contains { $0.isClosed } }

    /// Nil if every sidebar shows the trees, or none of them does while this is off.
    @objc static func problem() -> String? {
        for sidebar in RTViews(RTRadianTabList) {
            guard let view = RTListIn(sidebar), let order = TabOrder(sidebar) else { continue }
            var rows: [UUID: NSView] = [:]
            for row in RTTabsIn(view) { if let tab = TabOrder.tab(of: row) { rows[tab] = row } }
            let tabs = order.ids.filter { rows[$0] != nil }
            var copy = forest
            let shape = copy.shape(tabs), hasTrees = isOn && shape.hasTree.contains(true)
            let left = rows.values.map { RTTabFrame($0).minX }.min() ?? 0
            var bottom = -CGFloat.infinity
            for (index, tab) in tabs.enumerated() {
                let row = rows[tab]!, isHidden = isOn && shape.hiddenIn[index] != nil
                if row.frame.minX - left != (hasTrees ? inset(shape.depths[index], in: view) : 0) { return "a tab isn't as far to the right as its tree says" }
                if row.isHidden != isHidden { return isHidden ? "a tab in a closed tree is showing" : "a tab is hidden" }
                if row.subviews.contains(where: { $0 is TreeArrow }) != (isOn && shape.hasTree[index]) { return "a tab has the wrong arrow" }
                if let highlight = RTObject(row, "surface") as? NSView, highlight.superview === view, highlight.frame != RTTabFrame(row) { return "a tab's highlight isn't as wide as the list" }
                if isHidden { continue }
                if row.frame.minY < bottom - 0.5 { return "a tab is on top of another" }
                bottom = row.frame.maxY
            }
        }
        return nil
    }

    // MARK: Saving

    private static func saveSoon() {
        guard saved != forest.changes else { return }
        saved = forest.changes
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(save), object: nil)
        perform(#selector(save), with: nil, afterDelay: 0.5)
    }

    @objc static func save() { forest.save(to: file, without: secret) }
}
