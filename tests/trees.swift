// How trees follow the order of the tabs.
import Foundation

@main enum Test {
    static var names: [String: UUID] = [:]
    static func tab(_ name: Character) -> UUID {
        if names[String(name)] == nil { names[String(name)] = UUID() }
        return names[String(name)]!
    }

    /// "A.b..cD" is A with b in it, which has c in it, and then D.
    static func plant(_ text: String) -> (Forest, [UUID]) {
        var forest = Forest(), tabs: [UUID] = [], above: [UUID] = [], depth = 0
        for character in text {
            if character == "." { depth += 1; continue }
            above = Array(above.prefix(depth))
            forest.setParent(of: tab(character), to: above.last)
            above.append(tab(character))
            tabs.append(tab(character))
            depth = 0
        }
        return (forest, tabs)
    }

    static func draw(_ forest: inout Forest, _ order: String) -> String {
        let depths = forest.shape(order.map(tab)).depths
        return zip(order, depths).map { String(repeating: ".", count: $1) + String($0) }.joined()
    }

    static func expect(_ found: String, _ wanted: String, _ what: String) {
        if found == wanted { return }
        print("\(what): \(found) instead of \(wanted)")
        exit(1)
    }

    static func main() {
        var (forest, tabs) = plant("A.b..c.dE")
        expect(draw(&forest, "AbcdE"), "A.b..c.dE", "an unchanged order")
        expect(String(forest.size(of: 0, in: tabs)), "3", "the size of a tree")
        expect(draw(&forest, "AbXcdE"), "A.b..X..c.dE", "a new tab in the middle of a tree")
        expect(draw(&forest, "AbXcdYE"), "A.b..X..c.dYE", "a new tab below a tree")

        (forest, tabs) = plant("A.b..c.dE")
        forest.remove(tab("A"), from: tabs, firstTakesOver: false)
        expect(draw(&forest, "bcdE"), "b.cdE", "closing a parent")
        (forest, tabs) = plant("A.b..c.dE")
        forest.remove(tab("A"), from: tabs, firstTakesOver: true)
        expect(draw(&forest, "bcdE"), "b.c.dE", "closing a parent whose first tab takes over")
        (forest, tabs) = plant("A.b..c.dE")
        forest.remove(tab("b"), from: tabs, firstTakesOver: false)
        expect(draw(&forest, "AcdE"), "A.c.dE", "closing one in the middle")
        (forest, _) = plant("A.b..c.dE")
        expect(draw(&forest, "AbdEc"), "A.b.dEc", "moving a tab out of its tree")

        (forest, _) = plant("A.b..c.dE")
        forest.setClosed(tab("A"), true)
        let hidden = forest.shape("AbcdE".map(tab)).hiddenIn
        expect("\(hidden.map { $0 == tab("A") })", "[false, true, true, true, false]", "a closed tree")
        _ = forest.shape("AE".map(tab))
        expect("\(forest.isClosed(tab("A")))", "false", "a closed tab that's alone")

        (forest, _) = plant("A.b")
        forest.saw("Ab".map(tab))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        forest.save(to: file, without: [])
        var again = Forest(from: file)
        expect(draw(&again, "Ab"), "A.b", "a saved tree")
        forest.save(to: file, without: [tab("b")])
        again = Forest(from: file)
        expect(draw(&again, "Ab"), "Ab", "a private tab")
        try? FileManager.default.removeItem(at: file)
        print("trees: ok")
    }
}
