// The order of a window's tabs, straight from Radian's memory. Looking a tab up by name takes too long to do for every
// tab each time the sidebar changes, so the types are checked once and the values are then read in place.
import AppKit

private protocol Holder { static var held: Any.Type { get } }
extension Array: Holder { fileprivate static var held: Any.Type { Element.self } }
extension Optional: Holder { fileprivate static var held: Any.Type { Wrapped.self } }

struct TabOrder {
    private struct Places {
        let ids, selection, space, item: Int
        let itemType: Any.Type
        let tab: UInt32
    }

    /// Nil if Radian keeps any of this in another way.
    private static let places: Places? = {
        guard let model = RTClass(RTRadianWindowModel).flatMap(Layout.offsets(ofClass:)), let list = RTClass(RTRadianTabList).flatMap(Layout.offsets(ofClass:)), let row = RTClass(RTRadianTabRow).flatMap(Layout.offsets(ofClass:)),
              let ids = model["_tabIDs"], let selection = model["_selection"], let space = list["space"], let item = row["item"],
              let one = (ids.type as? Holder.Type)?.held, ids.type is any Collection.Type, holds(one, UUID.self),
              let selected = (selection.type as? Holder.Type)?.held, selected == one, holds(space.type, Int.self),
              let tab = Layout.enumCase("tab", of: item.type), tab.type.map({ $0 == one }) == true else { return nil }
        return Places(ids: ids.offset, selection: selection.offset, space: space.offset, item: item.offset, itemType: item.type, tab: tab.tag)
    }()

    static var isSupported: Bool { places != nil && sessionID != nil }

    /// Radian's ids are structs with only a raw value.
    private static func holds(_ type: Any.Type, _ value: Any.Type) -> Bool {
        let fields = Layout.fields(ofStruct: type)
        return fields.count == 1 && fields[0].type == value
    }

    private let model: AnyObject
    private let places: Places
    private func address(_ offset: Int) -> UnsafeMutableRawPointer { Unmanaged.passUnretained(model).toOpaque() + offset }

    /// The space the list is for.
    let space: Int

    /// Of the window that a RTRadianTabList is in.
    init?(_ sidebar: NSView) {
        guard let places = Self.places, let model = RTObject(sidebar, "model") as AnyObject? else { return nil }
        self.model = model
        self.places = places
        space = (Unmanaged.passUnretained(sidebar).toOpaque() + places.space).load(as: Int.self)
    }

    /// Of every space, pinned and saved tabs too. Radian doesn't notice that this changes until something else does.
    var ids: [UUID] {
        get { address(places.ids).assumingMemoryBound(to: [UUID].self).pointee }
        nonmutating set { address(places.ids).assumingMemoryBound(to: [UUID].self).pointee = newValue }
    }

    var selection: UUID? { address(places.selection).assumingMemoryBound(to: UUID?.self).pointee }

    /// The tab that one of Radian's sessions is the page of.
    static func tab(ofSession session: NSObject) -> UUID? {
        guard let id = sessionID else { return nil }
        return (Unmanaged.passUnretained(session).toOpaque() + id).loadUnaligned(as: UUID.self)
    }

    private static let sessionID: Int? = {
        guard let id = RTClass(RTRadianSession).flatMap(Layout.offsets(ofClass:))?["id"], holds(id.type, UUID.self) else { return nil }
        return id.offset
    }()

    private static let modes = NSMapTable<AnyObject, NSNumber>.weakToStrongObjects()

    /// Private until it's certain that it isn't.
    var isPrivate: Bool {
        if let known = Self.modes.object(forKey: model) { return known.boolValue }
        let mode = Value(model, "request")?["mode"]
        let isPrivate = mode.map { Layout.enumCase("normal", of: $0.type)?.tag != Layout.tag(of: $0.memory, type: $0.type) } ?? true
        Self.modes.setObject(NSNumber(value: isPrivate), forKey: model)
        return isPrivate
    }

    /// Which window's tabs these are.
    var window: ObjectIdentifier { ObjectIdentifier(model) }

    /// Nil if the row isn't an ordinary tab's.
    static func tab(of row: NSView) -> UUID? {
        guard let places else { return nil }
        let item = Unmanaged.passUnretained(row).toOpaque() + places.item
        guard Layout.tag(of: item, type: places.itemType) == places.tab else { return nil }
        return item.loadUnaligned(as: UUID.self)
    }
}

extension Layout {
    static func offsets(ofClass owner: AnyClass) -> [String: Field]? {
        fields(ofClass: owner).map { Dictionary($0.map { ($0.name, $0) }) { first, _ in first } }
    }
}
