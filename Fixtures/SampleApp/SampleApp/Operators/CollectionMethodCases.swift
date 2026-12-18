import Foundation

// collection-method: a method of a collection or a string swapped for its counterpart, or a filter, a sort or a
// reversal removed. Syntax does not show the type of the receiver, so a call on a type that lacks the counterpart does
// not compile (CM10).

enum CollectionMethodCases {
    // CM1: first ↔ last, on a list whose ends differ in the test
    static func newest(_ ids: [Int]) -> Int? { ids.last }  // @case CM1-last

    // CM2: hasPrefix ↔ hasSuffix
    static func isCommand(_ text: String) -> Bool { text.hasPrefix("/") }  // @case CM2-prefix

    // CM3: the filter is removed; the test passes no empty name, so the removal survives (a gap in the test)
    static func visibleNames(_ names: [String]) -> [String] { names.filter { !$0.isEmpty } }  // @case CM3-filter

    // CM4: the sort is removed before a sum, which does not depend on the order (equivalent)
    static func total(_ values: [Int]) -> Int { values.sorted().reduce(0, +) }  // @case CM4-sorted

    // CM5: min() ↔ max()
    static func lowest(_ values: [Int]) -> Int { values.min() ?? 0 }  // @case CM5-min

    // CM6: suffix(n) ↔ prefix(n), and dropFirst ↔ dropLast. A `prefix` call is not swapped here: the project declares
    // a member named `prefix` (IR4)
    static func last2(_ text: String) -> String { String(text.suffix(2)) }  // @case CM6-suffix
    static func tail(_ values: [Int]) -> [Int] { Array(values.dropFirst()) }  // @case CM6-drop

    // CM7: contains(where:) ↔ allSatisfy
    static func hasNegative(_ values: [Int]) -> Bool { values.contains(where: { $0 < 0 }) }  // @case CM7-contains

    // CM8: the reversal is removed
    static func undoOrder(_ steps: [String]) -> [String] { Array(steps.reversed()) }  // @case CM8-reversed

    // CM9: a member of the project named `first` keeps every `first` of the project from being swapped, so
    // `RouteStop.first` and `stops.first` below make no mutant; `last` still does
    static func ends(_ stops: [RouteStop]) -> String { (stops.first?.name ?? "") + (stops.last?.name ?? "") }  // @case CM9-ends

    // CM10: a Set has no order of its own: without the sort, the two branches of the switch have different types
    // (Set and Array), and the mutant is reported as CompileError
    static func sortedTags(_ tags: Set<String>) -> [String] { tags.sorted() }  // @case CM10-set
}

struct RouteStop {
    var name: String
    static let first = RouteStop(name: "start")
}
