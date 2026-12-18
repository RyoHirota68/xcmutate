import Foundation
import Testing
@testable import SampleApp

/// collection-method. CM3 is left with a gap in the test on purpose; CM4 is equivalent.
@MainActor
@Suite struct CollectionMethodCasesTests {
    @Test func cm1Newest() {
        #expect(CollectionMethodCases.newest([1, 2, 3]) == 3)
    }

    @Test func cm2IsCommand() {
        #expect(CollectionMethodCases.isCommand("/help"))
        #expect(!CollectionMethodCases.isCommand("help/"))
    }

    /// CM3: no empty name in the input
    @Test func cm3VisibleNames() {
        #expect(CollectionMethodCases.visibleNames(["a", "b"]) == ["a", "b"])
    }

    @Test func cm4Total() {
        #expect(CollectionMethodCases.total([3, 1, 2]) == 6)
    }

    @Test func cm5Lowest() {
        #expect(CollectionMethodCases.lowest([4, 2, 9]) == 2)
    }

    @Test func cm6Ends() {
        #expect(CollectionMethodCases.last2("abcd") == "cd")
        #expect(CollectionMethodCases.tail([1, 2, 3]) == [2, 3])
    }

    @Test func cm7HasNegative() {
        #expect(CollectionMethodCases.hasNegative([1, -1]))
    }

    @Test func cm8UndoOrder() {
        #expect(CollectionMethodCases.undoOrder(["a", "b"]) == ["b", "a"])
    }

    @Test func cm9Ends() {
        #expect(CollectionMethodCases.ends([RouteStop(name: "a"), RouteStop.first, RouteStop(name: "b")]) == "ab")
    }

    @Test func cm10SortedTags() {
        #expect(CollectionMethodCases.sortedTags(["b", "a"]) == ["a", "b"])
    }
}
