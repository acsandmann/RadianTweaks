// What a tab's menu gets for trees.
import AppKit

private final class TreeCommand: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func act(_ item: NSMenuItem) { run() }
}

private extension NSMenuItem {
    convenience init(_ title: String, enabled: Bool = true, _ run: @escaping () -> Void) {
        self.init(title: title, action: nil, keyEquivalent: "")
        set(enabled: enabled, run)
    }

    func set(enabled: Bool, _ run: @escaping () -> Void) {
        let action = TreeCommand(run)
        (target, self.action, representedObject) = (enabled ? action : nil, enabled ? #selector(TreeCommand.act) : nil, action)
        isEnabled = enabled
    }

    /// Shows instead of the item above it while Option is down.
    func forOption() -> NSMenuItem {
        isAlternate = true
        keyEquivalentModifierMask = .option
        return self
    }
}

extension Trees {
    @objc(addTo:for:) static func add(to menu: NSMenu, for input: NSView) {
        var next: NSView? = input
        while let current = next, current.superview.flatMap(list) == nil { next = current.superview }
        guard isOn, let row = next, let view = row.superview, let list = list(view), let sidebar = sidebar(of: view), let order = TabOrder(sidebar),
              let tab = TabOrder.tab(of: row), let index = list.tabs.firstIndex(of: tab),
              let close = menu.items.first(where: { $0.title == "Close" }) else { return }  // it's for several tabs, or not in English
        let tabs = list.tabs, rows = list.rows
        let tree = index...(index + forest.size(of: index, in: tabs))
        let parent = forest.parent(of: tab)

        func closeTabs(_ closing: [UUID]) {
            // The tree of a closed one is a part of it.
            let all = Set(closing), hidden = tabs.enumerated().filter { list.shape.hiddenIn[$0.offset].map(all.contains) ?? false }.map(\.element)
            closeAll(tabs.filter(all.union(hidden).contains), rows: rows, order: order)
        }
        func each(_ title: String) { for tab in tabs[tree] { rows[tab].map { _ = RTPickForTab($0, title) } } }
        func insert(_ items: [NSMenuItem], below: Bool = true, at title: String) {
            guard let place = menu.items.firstIndex(where: { $0.title == title }) else { return }
            for (index, item) in items.enumerated() { menu.insertItem(item, at: place + index + (below ? 1 : 0)) }
        }

        if tree.count > 1 {
            insert([NSMenuItem("Bookmark Tree") { each("Add to Bookmarks") }], at: "Add to Bookmarks")
            insert([NSMenuItem("Sleep Tree") { each("Sleep Tab") }], at: "Sleep Tab")
            menu.insertItem(NSMenuItem("Close Tree") { closeAll(Array(tabs[tree]), rows: rows, order: order) }, at: menu.index(of: close) + 1)
        }
        // For Radian the tabs of a closed tree are others too.
        if forest.isClosed(tab) {
            menu.items.first { $0.title == "Close Other Tabs" }?.set(enabled: tree.count < tabs.count) { closeTabs(Array(tabs[..<tree.lowerBound]) + Array(tabs[(tree.upperBound + 1)...])) }
            menu.items.first { $0.title == "Close Tabs Below" }?.set(enabled: tree.upperBound + 1 < tabs.count) { closeTabs(Array(tabs[(tree.upperBound + 1)...])) }
        }
        let siblings = tabs.indices.filter { $0 != index && forest.parent(of: tabs[$0]) == parent }
        let above = siblings.filter { $0 < index }.map { tabs[$0] }, below = siblings.filter { $0 > index }.map { tabs[$0] }
        insert([NSMenuItem("Close Other Sibling Tabs", enabled: !siblings.isEmpty) { closeTabs(above + below) }.forOption()], at: "Close Other Tabs")
        insert([NSMenuItem("Close Sibling Tabs Below", enabled: !below.isEmpty) { closeTabs(below) }.forOption()], at: "Close Tabs Below")
        insert([NSMenuItem("Close Tabs Above", enabled: index > 0) { closeTabs(Array(tabs[..<index])) },
                NSMenuItem("Close Sibling Tabs Above", enabled: !above.isEmpty) { closeTabs(above) }.forOption()], below: false, at: "Close Tabs Below")
    }
}
