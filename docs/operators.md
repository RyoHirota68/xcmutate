# Mutation operators

An operator is one kind of mechanical change. There are 34; 19 are on by default. Which ones are on follows a rule applied to measurements on public packages ([below](#the-rule)). Turn operators off with `disabledOperators` / `--disable-operator` and the off-by-default ones on with `enabledOperators` / `--enable-operator` ([configuration.md](configuration.md)).

## Operators that are on by default

| Name | Change |
|------|--------|
| `equality-flip` | `==` ↔ `!=` |
| `boundary` | `<` ↔ `<=`, `>` ↔ `>=`. Only the boundary moves; `>` is never turned into `<` |
| `logical-connector` | `&&` ↔ `\|\|` (operands are parenthesized so that the shape of the expression tree is kept) |
| `negation-removal` | `!x` → `x` |
| `boolean-literal` | `true` ↔ `false` |
| `ternary-swap` | `c ? a : b` → `c ? b : a` (not made when both branches have the same text). Embedded as the condition negated, `(switch ? !(c) : c) ? a : b`, which is the same change: the ternary itself stays as written, so branches whose types only the context unifies (`return round ? Circle() : Square()` as `any Shape`) still compile |
| `side-effect-removal` | A call statement whose result is discarded is removed (see [Statement removal](#statement-removal)) |
| `return-value` | The expression of an explicit `return` becomes another value. If it is a payload-free enum case (`.none`), up to two other cases returned by the same function are used. Otherwise the declared return type decides: Optional → `nil`, array or set → `[]`, dictionary → `[:]`, `String` → `""`, number → `0`. The outermost type decides: a member type of these (`Array<Element>.Index`, `Dictionary<Key, Value>.Keys`) and a function type, also one that returns an optional (`() -> Int?`), get no value; an optional function (`(() -> Int)?`) gets `nil`. Aliases are not followed |
| `early-return` | In a function that declares `var flag = false`, sets `flag = true` inside a loop and ends with `return flag` or `return flag ? A : B`, the assignment becomes `return true` or `return A` |
| `loop-control` | An unlabeled `continue` ↔ `break` inside a loop (a `break` inside a `switch` inside a loop included). A `continue` inside a `switch` is not turned into `break` when no statement of the loop body follows the `switch` (the same behavior), nor when a variable declared without a value before the `switch` (`let value: Int`, or `@Wrapper var value: Int`, whose wrapper may give it no value; not a `var` written as `T?` or `T!`, which starts as `nil`) and not assigned by a plain `value = …` statement before the `switch` is used after it (directly, or in a local function that a statement after it calls), unless the `continue`'s case assigns it first and nothing after the `switch` assigns it again: the `break` would read it uninitialized (or assign a `let` twice), and the whole function would not compile. An assignment in a branch before the `switch` does not count, so such a mutant is not made either. A `continue` outside a `switch` is not turned into `break` when its loop is a `while` or `repeat` that no other `break` leaves (a `break` inside `#if` does not count), whose condition neither reads a parameter or `self` nor binds a value (`while let`, `while case`), and the `break` is not known to end well: the compiler may treat such a loop as never ending (it folds `while true`, and also conditions such as `1 < 2` or a local `let` set to `true`), and the `break` would reach an end it refuses ("missing return", an `init` that does not assign every stored property, a variable read before it is assigned). It is known to end well when no `defer` comes before the loop, it is not in an `init`, it is not in a `guard`'s `else` with nothing after it there, and either nothing follows it up to the end of a function or closure that returns nothing (a `func` without a return type or with `Void`, a `set` / `willSet` / `didSet`, a closure with `-> Void` or with a `return` of its own and none of a value), or a statement follows it after the block that holds it and reads no variable declared without a value before it. Statements after the loop in its own block run only if it ends and are not examined; a local declaration other than a variable, and an `#if`, do not count as following it |
| `normalization-removal` | A string-normalizing call is removed: `lowercased()`, `uppercased()`, `trimmingCharacters(in:)`, `localizedLowercase`, `localizedUppercase`. When an optional chain continues around the call, the whole chain is the replaced range. The receiver is written as `String(describing: receiver)`: the same text for a `String`, and one type in both branches of the switch when the receiver is a `Character` or a `Substring` |
| `condition-negation` | A Boolean condition of an `if` / `guard` that contains no operator is negated (`if items.isEmpty` → `if !(items.isEmpty)`). Not for `while` |
| `return-negation` | The expression of a `return` in a function or getter that returns `Bool`, or its single-expression body, is negated. Not made for comparisons, logical operations, literals or `!x`, which other operators cover |
| `operand-removal` | One operand of `&&` / `\|\|` is removed: `a && b` → `true && b` and `a && true`; for `\|\|` the constant is `false` |
| `min-max` | `min` ↔ `max` with two unlabeled arguments |
| `empty-body` | The body of a function without a return value does nothing. One mutant per function. Not made when the body consists only of call statements, early-exit `guard`s and `return` (statement removal covers those one by one), nor for `init`, `deinit`, functions that return a value, or closures |
| `switch-case-removal` | One `case` of a `switch` that has a `default` stops matching, so control falls to `default`. Not made when the body equals the `default` body or differs from it only by bare `break`s and calls that are never mutated (logging, `aridCalls`), for cases with a `where` clause, for a `switch` that has only `@unknown default`, or one that contains `#if` |
| `condition-constant` | The condition of an `if` → `false`: the body is skipped, and an `else` runs instead. One mutant per `if`. Never `true`. Not made for an `if` without `else` whose body is only logging. Not for `while` |
| `guard-removal` | The condition of a single-condition `guard` → `true`: the early exit no longer happens |

## Operators that are off by default

| Name | Change | Why off |
|------|--------|---------|
| `arithmetic` | `+` ↔ `-`, `*` ↔ `/`. Not made when a string, array or dictionary literal is anywhere in an operand, when an operand is text by the name of the call that makes it (`a.lowercased() + b`, `String(n) + unit`), for `x * 0` (it would divide by zero) and when both operands are number literals | Types are unknown to a syntactic tool, so string concatenation `+` is rewritten too and fails to compile, sometimes as "too complex to type-check": 18 of 90 mutants (20%) did not compile. A cursor that no longer advances also makes loops endless (12 timeouts among 63 reached) |
| `compound-assignment` | `+=` ↔ `-=`, `*=` ↔ `/=` (not when the right side is a string, array or dictionary literal) | Same typing problem (`text += suffix`): 8 of 14 did not compile. A loop counter `i += 1` turned into `i -= 1` never ends, and each such mutant waits for its timeout |
| `nil-coalescing-default` | A numeric or string literal on the right of `??` changes (`n ?? 0` → `n ?? 1`, `s ?? "none"` → `s ?? ""`) | 2 of 26 did not compile, only 6 were reached. When both values fall on the same side of a later check, the mutant is equivalent |
| `try-optional-nil` | `try? f()` → `nil`, the result of a failing call. Not made where statement removal or `return-value` already makes the same change | 9 of 29 reached mutants (31%) were equivalent and none of its survivors was a test gap. `try?` is written where a failure is tolerable, so the code around it often gives the same result either way: `(try? existing()) ?? create()`, or one of several attempts of which an earlier one already succeeds |
| `condition-removal` | In an `if` / `guard` with two or more conditions, one expression condition at a time becomes `true` | 8 of 40 reached mutants (20%) were equivalent: conditions that only decide which of two traps fires (`guard a, b else { preconditionFailure() }`), checks that cannot fail, a check that a later step makes up for. It also found 7 real gaps (validation with several conditions of which one is never tested alone), so switch it on for such code |
| `return-case` | The expression of a `return` that is an enum case with arguments (`.failure(error)`) becomes another value that the same function returns and that needs nothing from the place where it was written: a case without arguments, or a case whose arguments are literals and such cases (`.none`, `.failure(.invalid)`). At most two per `return` | Only 8 mutants on real code so far (6 detected, 2 gaps); not enough to switch it on |
| `implicit-return-value` | The single expression of a body that returns a value (function, getter, subscript, closure with a declared return type) becomes another value by the declared type, as for `return-value`: Optional → `nil`, array or set → `[]`, dictionary → `[:]`, `String` → `""`, number → `0`. Not made when the expression is a literal (a constant), for `Bool` (`return-negation` covers it), for `try? f()`, or in a result builder | 32 mutants on real code, none failed to compile; of 19 reached, 17 detected, 1 gap, 1 equivalent. One short of the 20 reached mutants that the rule asks for |
| `closure-statement-removal` | A call statement whose result is discarded, inside a closure that syntax shows not to be a result builder (see [Statement removal](#statement-removal)) | Only 6 mutants on real code (libraries have few such closures): 3 detected, 1 gap, 2 not reached |
| `collection-method` | A method of a collection or a string becomes its counterpart: `first` ↔ `last` (also with `where:`), `prefix(n)` ↔ `suffix(n)`, `dropFirst` ↔ `dropLast`, `hasPrefix` ↔ `hasSuffix`, `min()` ↔ `max()`, `allSatisfy` ↔ `contains(where:)`. Or a `filter`, `sorted` or `reversed()` call is removed, and its receiver is used as it is. See [Collection and string methods](#collection-and-string-methods) | New, so it starts off. On Muter's sample projects it made 10 mutants, all compiled and reached: 7 detected, 2 gaps, 1 equivalent. Fewer than the 20 reached mutants that the rule asks for |
| `bitwise` | `&` ↔ `\|`, `<<` ↔ `>>`, `&<<` ↔ `&>>`, and `~x` → `x`. Not made for a shift by a literal zero, when both operands are number literals (a constant such as `1 << 3`), or for a protocol composition in the place of an expression (`(Service & Logging).self`). See [Bit operations](#bit-operations) | New, so it starts off. On real code it made 71 mutants, none failed to compile; of 51 reached, 49 were detected and 2 were equivalent (3.9%) |
| `bitwise-assignment` | `&=` ↔ `\|=`, `<<=` ↔ `>>=`, `&<<=` ↔ `&>>=`, replaced as a statement (as `compound-assignment` is) | New, so it starts off. On real code it made 20 mutants, none failed to compile; all 15 reached were detected. Fewer than the 20 reached mutants that the rule asks for |
| `argument-removal` | One labeled argument of a call is removed, so that the parameter's default value is used (`Request(url: u, timeout: 5)` → `Request(url: u)`). Only for calls of functions, initializers and enum cases that the project declares, and only when the parameter has a default value. See [Argument removal](#argument-removal) | New, so it starts off. On real code it made 76 mutants, none failed to compile; of 8 reached, 2 were detected and 6 survived as gaps, none equivalent. Fewer than the 20 reached mutants that the rule asks for |
| `decode-if-present-nil` | In a hand-written `init(from:)`, the value of `try c.decodeIfPresent(T.self, forKey: .k)` is dropped as `nil` after the call: `c.decodeIfPresent(…).flatMap { _ in T?.none }`. The call is still made once, so a malformed value still throws, and a missing or null field gives `nil` as before. Only where the call is the value of an assignment or a binding. See [Decoding](#decoding) | New, so it starts off. Not yet measured on real code |
| `decode-wrong-key` | In a hand-written `init(from:)`, the key of a decode call becomes another key that the same container decodes in the initializer with the same method and type (`forKey: .stock` → `forKey: .reserved`). One mutant per call. See [Decoding](#decoding) | New, so it starts off. Not yet measured on real code |
| `decode-error-to-nil` | In a hand-written `init(from:)`, `try c.decode(T.self, forKey: .k)` becomes `try? …` where the value goes to a destination declared `T?`: a missing key or a value of the wrong type no longer throws. See [Decoding](#decoding) | New, so it starts off. Not yet measured on real code |

### The rule

An operator is on by default when, on real code, at most 5% of its mutants fail to compile (each failure costs a rebuild) and at most 10% of the mutants that the tests reach are equivalent (an equivalent survivor costs a reader time and teaches nothing). A default is changed only on at least 20 reached mutants; a new operator starts off. The share of mutants that tests detect is not part of the rule: it measures the tests, not the operator.

**How it was measured.** On 2026-11-21, with an earlier development version of the tool, every operator was switched on and run on seven public packages at fixed commits, on macOS: SwiftyJSON 5.0.2, swift-http-types 1.4.0, Expression 0.13.9, Files 4.3.0, Version 2.2.0, and BonMot and FFCParserCombinator as they ship among Muter's sample projects. That made 2,245 mutants. The tests reached 1,801 of them, detected 1,456 and let 345 survive; 45 did not compile. Every survivor of the operators in question was read and classified. "Equivalent" is therefore a judgment made by reading the code, and a survivor that could not be settled that way does not count as equivalent. `scripts/operator-campaign.sh` repeats the measurement.

The result for the operators that are on. Their share of equivalent mutants among the reached ones: `boundary` 9.6%, `side-effect-removal` 7.3%, `boolean-literal` 5.9%, `switch-case-removal` 5.5%, `guard-removal` 1.3%, the others about 3% or less. Some of these come from a sample, and `normalization-removal`, `loop-control` and `min-max` rest on fewer than 20 reached mutants.

**What the measurement does not cover.** Five of the seven packages are small libraries, and none is an app.

Your code may therefore differ. `guard-removal` in particular is on because, in the packages measured, a single-condition `guard` is mostly validation whose error path lacks a test; in code where guards mostly skip work that is already done (`guard !isLoading else { return }`), its survivors will more often be equivalent, and `--disable-operator guard-removal` (or `disabledOperators` in the config file) turns it off.

## Collection and string methods

`collection-method` knows the standard library's methods only by name: syntax does not show the type of the receiver. It takes a call when its name and the shape of its arguments fit:

| Call | Becomes |
|------|---------|
| `x.first`, `x.last`, `x.first(where: p)`, `x.last { … }` | the other end |
| `x.prefix(n)`, `x.suffix(n)` (one unlabeled argument) | the other end |
| `x.dropFirst()`, `x.dropLast(n)` | the other end |
| `s.hasPrefix(t)`, `s.hasSuffix(t)` | the other end |
| `x.min()`, `x.max()` (no arguments) | the other one |
| `x.allSatisfy(p)`, `x.allSatisfy { … }` | `x.contains(where: p)`, `x.contains { … }` |
| `x.contains(where: p)`, `x.contains { … }` | `x.allSatisfy(p)`, `x.allSatisfy { … }` |
| `x.filter(p)`, `x.filter { … }`, `x.sorted()`, `x.sorted(by: p)`, `x.sorted { … }`, `x.reversed()` | `x` |

It does not take `contains(x)` (it looks for an element and has no counterpart), `min(by:)` and `max(by:)`, `prefix(while:)`, `prefix(upTo:)` and the like, a name without a receiver (`.first`, an enum case), a receiver that starts with a capital letter (a type: `Route.first`), the left side of an assignment, or a `filter` on a `lazy` chain.

**False matches.** A call of one of these names on a type of your own is not the standard library's. When any type, extension or protocol of the project declares a member of the name (`var first: Step`, `static let first`, `func contains(where:)`), the tool takes no call of that name anywhere in the project. Members of other modules are not known, and some types of the standard library lack the counterpart. Those mutants do not compile:

- `set.last` and `dictionary.last`: a `Set` or a `Dictionary` has `first` but no `last`;
- `tags.sorted()` on a `Set`, `text.reversed()` on a `String`: the call returns an `Array` or a `ReversedCollection`, which is another type than the receiver, so the two branches of the switch have different types;
- `x.dropLast()` on a sequence that is not a collection.

The tool reports such a mutant as CompileError, removes it and builds again ([usage.md](usage.md#mutants-that-do-not-compile)). It is not counted in the score and does not fail a gate, but each one costs a build. A `filter` keeps the type of an array, a string, a set and a dictionary. The removal of `sorted` and `reversed()` compiles on an array: with the receiver in the other branch of the switch, the compiler takes the `reversed()` that returns an array.

**Measured on 2026-12-18**, with the operator on and on the code as it is:

| Code | Mutants | Did not compile | Reached | Detected | Survived (equivalent) |
|------|--------:|----------------:|--------:|---------:|----------------------:|
| BonMot (Muter's sample projects) | 7 | 0 | 7 | 5 | 2 (0) |
| FFCParserCombinator (Muter's sample projects) | 3 | 0 | 3 | 2 | 1 (1) |
| Alamofire and Kingfisher (type-checked only, as in `scripts/verify-public-corpus.sh`) | 46 | 0 | – | – | – |
| The fixture (`Fixtures/SampleApp`, cases written for it) | 17 | 1 | 16 | 11 | 4 (1) |

The survivors on BonMot were gaps: a feature lookup whose tests never ask for a feature the font lacks (`filter` removed), and a style stack that the tests never fill with more than one element (`last` → `first`). The equivalent one on FFCParserCombinator takes the first Unicode scalar of a character, and its tests use characters of one scalar (`first` → `last`). The one that did not compile in the fixture was written for that (`tags.sorted()` on a `Set`). Adding the operator changed no verdict of the other operators on these projects.

## Bit operations

`bitwise` finds tests that never check the exact value of a bit operation: a mask taken with `&` that is never tested with a bit outside it, flags combined with `|` that are never checked one by one, a shift whose direction no test notices. `bitwise-assignment` does the same for the compound assignments.

These are not made:

- a replacement by `^`. `a | b` and `a ^ b` differ only where both have a bit set, and code that sets a bit has usually just cleared it or checked that it is clear; `a & b` → `a ^ b` gives nothing that `a & b` → `a | b` does not;
- the overflow operators `&+`, `&-`, `&*` and their assignments → `+`, `-`, `*`. They differ only when the value overflows, and the tests measured never made one overflow;
- a shift by a literal zero (`flags << 0`), which is the same in either direction;
- an expression whose operands are number literals only (`1 << 3`, `~0`): a constant, as for `arithmetic`, and in a place without a context type the nested switches make the type checker give up.
- an `&` between two names that start with a capital letter (`(Service & Logging).self`): in the place of an expression, the parser cannot tell a protocol composition from a value.

**Measured on 2026-12-21**, with the operators on and the default operators off, on the seven packages of the [operator campaign](#the-rule) and on three modules of swift-collections 1.3.0 (`BitCollections`, `HashTreeCollections`, `RopeModule`), which use bit operations throughout:

| Code | Operator | Mutants | Did not compile | Reached | Detected | Survived (equivalent) |
|------|----------|--------:|----------------:|--------:|---------:|----------------------:|
| The seven packages | `bitwise` | 3 | 0 | 3 | 1 | 2 (2) |
| swift-collections | `bitwise` | 68 | 0 | 48 | 48 | 0 |
| swift-collections | `bitwise-assignment` | 20 | 0 | 15 | 15 | 0 |

The equivalent ones are an ASCII check in swift-http-types (`$0 & 0x80 == 0` → `|`), whose slower path gives the same result. Most mutants detected in swift-collections made a precondition of the collection fail (counted as Crash). The packages have no `bitwise-assignment` mutant.

The forms that are not made, from the same runs: 54 replacements by `^` (39 reached, 16 survived; at least 14 of these equivalent, and the other 2 could not be settled by reading the code) and 114 replacements of an overflow operator (106 reached, all survived and equivalent). The constants that are now left alone made 10 mutants, all flags of option sets in BonMot and Expression: 5 detected and 5 gaps.

## Argument removal

`argument-removal` finds tests that never check what a setting changes: a call passes a value for a parameter that has a default, and no test notices when the default is used instead.

Syntax does not show which declaration a call names, so the call is matched by name with the declarations of the project. A function or an enum case is matched by its name. An initializer is matched by the name of its type (`Request(…)`, `Request.init(…)`), and the memberwise initializer of a struct counts, with the initial value of a `var` as its default (`nil` for a `var` of type `T?` without one). A struct with a macro, a property wrapper or `#if` among its stored properties is left alone, its extensions included: the tool does not know what initializers the compiler writes for it. An argument is removed only when exactly one declaration of that name has parameters with all the labels left after the removal, and that declaration has a default value for the argument's label and takes the call as it is written. So, among the declarations that the tool knows, the call names the same one before and after the removal. It is not removed:

- when another declaration of the name could take the call after the removal (`Disk.save(at:data:)` next to a `Store.save(at:data: [UInt8]? = nil)`, `f(a:b:)` next to `f(a:c:)`, or two overloads that differ only in the type of the parameter): the call may come to name another one, and the removal would not compile or would mean another call;
- when the only such declaration cannot take the call as it is (a labeled parameter without a default that the call does not pass): the call names a declaration that the tool does not know, such as an inherited initializer;
- in an initializer of a class with a superclass or without a designated initializer of its own, of an actor without an initializer of its own, of an enum with a raw type (`init?(rawValue:)`), or of a type that conforms to a protocol of the project with an initializer in an extension (directly, through the protocols it inherits, through a type alias or a composition that the tool cannot follow, or through a protocol of another module when the project extends one of those with an initializer, as `extension Decodable { init(data:) }` does for `Codable`): the shorter call could name the initializer that it inherits;
- when the type of the parameter names a generic parameter of the declaration or of its type (also through a type alias of the type, and in an extension) (`default fallback: T? = nil`): the argument may be what fixes it;
- when an unlabeled argument follows it, the call has a trailing closure, or the call gives a label twice: the other arguments could move onto other parameters;
- when the argument is the text of the default value (`retries: 0` where the default is `0`): nothing would change;
- when the default is filled in by the compiler from the place of the call (`#file`, `#line`, `#isolation`) or from the type (`as type: T.Type = T.self`): the removal would leave the same value;
- in calls of functions that the project does not declare (Foundation, SwiftUI, other packages): their defaults cannot be read, and most such removals do not compile;
- for declarations in an extension of a type that the project does not declare (`extension UIColor { convenience init(red:green:blue:alpha: = 1) }`): the call may name a declaration of that other module;
- for methods of a class that may have a superclass of another module, also in its extensions, and for methods of a protocol of the project that such a class or a type of another module conforms to (`final class Draft: NSObject { func copy(deep: Bool = false) }`): the shorter call may name the superclass's method of the same name (`draft.copy()` names `NSObject.copy()`). A class may have one when the first type of its inheritance clause, where Swift requires a superclass to be written, or of the clause of a superclass in the project, names a type that is not a class or a protocol that the project declares at the top level (each member of a composition counts, without attributes such as `@unchecked`). A qualified name (`Foundation.Operation`) and a name that the project also gives to a type or a type alias inside another declaration count as such a type: the clause may name a class of another module with the same name. The same holds for the type that an extension names, when it is qualified by a name that the project does not declare (`extension Foundation.Operation`) or when the project gives its name to a type inside another declaration or only to a stub of the tests. The same holds for a protocol that names such a type in its inheritance clause (`protocol Pinned: UIView`), in a `where Self:` clause of the protocol, of an extension or of a method, or together with it in a composition or in the constraints of a generic parameter or an associated type (`T: UIView & Pinned`, `some UIView & Pinned`, `where T: UIView, T: Pinned`), also when the constraints of a generic parameter of a type are written in different places (`class Holder<T: UIView>` with `where T: Pinned` on a method or an extension). A few protocols of the standard library and of Apple's frameworks (`Equatable`, `Hashable`, `Codable`, `Identifiable`, `ObservableObject` and others) do not count; another protocol of another module in that place (`final class Model: Refreshing`) cannot be told from a class, so the class's methods are left alone too. When methods of several types have the same parameters, the call is left alone if one of those types is such a class. A method that a type declares itself, or in an extension of itself, is not affected by the protocols of other modules that it conforms to: the compiler prefers it to a method of the same name in an extension of such a protocol. A method in an extension of a protocol of the project is: when a type that conforms to the protocol (in its declaration or an extension), or a composition, a generic parameter or a `where Self:` clause with it, also names a protocol that the project does not declare (`struct Items: Sequence, Pageable`), the method is left alone, since the shorter call may name the other protocol's method (`items.reversed()` names `Sequence.reversed()`). This includes the protocols of the standard library;
- in an implicit member and in a chain that starts with one (`.init(…)`, `.preset(size: 2)`, `.primary.sized(2)`): its type is not written, and in the parentheses of the switch it may no longer take it from the context;
- for unlabeled arguments, trailing closures, `self.init` and calls through `super`, arid calls and arid labels such as `animated:`.

The tool reads the parameter lists from every Swift file of the repository, and only when the operator is on. A declaration in a file of the test side (one that imports a test framework, or one in a folder named like a test target that holds such a file: the rule that keeps files from being mutated) only keeps an argument from being removed: the code under test cannot see it. Declarations of other targets of the same repository count like those of the code under test. Files that git ignores (code that a build step generates) are not read, so their declarations are not known either. Declarations of other modules are not known: in a case that the rules above do not cover, when a project declaration and one of another module (a method of the same name, an initializer of a type of another module) could both take the call, a removal can make it name the other one, or not compile.

The mutant replaces the whole call. When the call is a statement of its own whose result is discarded and `side-effect-removal` removes that statement, the removal of an argument has the same range and is left out (`same-range-as-statement`). Calls inside expressions and declarations (`let policy = RetryPolicy(attempts: 5)`) are not affected.

**Measured on 2026-12-21**, with the operator on and the default operators off. The runs of NetNewsWire leave out the suites that stub the network, which time out on a runner of GitHub Actions. The runs used an earlier revision of the operator, which made more mutants; the table counts the mutants that the operator makes now (`xcmutate list`), with the outcome that each of them had in those runs. The rules added since only take mutants away:

| Code | Mutants | Did not compile | Reached | Detected | Survived (equivalent) |
|------|--------:|----------------:|--------:|---------:|----------------------:|
| The seven packages of the [operator campaign](#the-rule) | 6 | 0 | 6 | 1 | 5 (0) |
| The `Account` module of the NetNewsWire app (macOS, SwiftPM) | 70 | 0 | 2 | 1 | 1 (0) |

The survivors on SwiftyJSON are gaps: no test sets the maximal depth of nesting for the output (`maxObjectDepth`, removed in the first call and in the recursion) or checks the writing options that `rawString` passes on. On NetNewsWire, a message of the Feedly account was never checked with more than one status sent (`plural: "statuses"` removed). The earlier revision also made one equivalent mutant there (the interval of a save queue, which the tests cannot observe) and two detected ones on HTTPTypes and Expression that the operator no longer makes. Most of the module's mutants were not reached because its tests exercise the sync services through the suites that were left out.

The same runs tried two wider forms. Calls that the project does not declare: 767 of 871 such mutants on NetNewsWire (88%) and 265 of 369 on the seven packages (72%) did not compile. Without the conditions on the other declarations of the name: 15 of 303 did not compile (5%).

## Decoding

`decode-if-present-nil`, `decode-wrong-key` and `decode-error-to-nil` find tests of a hand-written `init(from:)` that only check that decoding succeeds. Such a test passes when a field's value is lost, read from another key, or when a required field may be missing:

```swift
init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    stock = try c.decodeIfPresent(Int.self, forKey: .stock)       // decode-if-present-nil, decode-wrong-key (.reserved)
    reserved = try c.decodeIfPresent(Int.self, forKey: .reserved) // decode-if-present-nil, decode-wrong-key (.stock)
    count = try c.decode(Int.self, forKey: .count)                // decode-error-to-nil, when `count` is declared `Int?`
}
```

A test that decodes `{"stock":12,"reserved":3,"count":1}` and checks each property detects the first four; one that expects an error for a payload without `count` detects the last. Equal values of `stock` and `reserved` in the test's payload hide `decode-wrong-key`.

Each is off by default and turned on by itself, on the command line or in the config file:

```bash
xcmutate run --since origin/main --enable-operator decode-wrong-key
```

```yaml
enabledOperators:
  - decode-if-present-nil
  - decode-wrong-key
  - decode-error-to-nil
```

The tool takes only this shape:

- an initializer `init(from:)` with that one parameter, which throws;
- a container that the body binds at its top level with `let c = try decoder.container(keyedBy: K.self)`, from the initializer's own decoder;
- calls `c.decode(T.self, forKey: .key)` and `c.decodeIfPresent(T.self, forKey: .key)`, with a plain `try`, the type written as a name (`Int`, `Foundation.URL`) and the key as an implicit member (`.key`), in the body itself.

These are left alone: synthesized implementations (they have no source), nested containers (`nestedContainer`, `superDecoder`), unkeyed and single-value containers, calls under `try?` or `try!`, calls in a closure or a local function, a type with generic arguments or an array type (`[Int].self`), a key written as `CodingKeys.key` or held in a variable, and every call of an initializer that declares the decoder's or a container's name again (a local variable, a closure parameter, a pattern).

`decode-if-present-nil` takes a call that is the whole value of an assignment or a binding (`stock = try …`, `let stock = try …`), not one inside a larger expression (`try c.decodeIfPresent(…) ?? 0`).

`decode-wrong-key` takes the key of the next call in the source with the same container, method and type and another key, from the start of the initializer again after the last call. A call without such a call makes no mutant. The other call may be on a line that did not change: with `--since`, only the call on a changed line is mutated. The stable key includes the key put in: when a decode call is added, removed or moved and the next call becomes another one, the mutant is another change with another key, so an `xcmutate accept` entry or a baseline entry for the old change does not carry over to it.

`decode-error-to-nil` needs the type of the destination: a local `let x: T? = try …`; an assigned local declared once, at the top level of the body before the assignment, with `T?` written; or, when the body declares no such name, a stored property declared `T?` or `Optional<T>` by the initializer's type, or for an extension by the type of that name declared at the top level of the same file. A destination of another type is left alone, since `try?` would need a fallback that the code does not have; so is a name that the body declares anywhere else (in a branch, as a parameter), and a property declared in another file, in a superclass or inside `#if`. A call inside a `do` with a `catch` is left alone too: the `catch` may already turn the error into `nil`, and the mutant would change nothing.

With `--since`, the part of the line that counts for the diff is the call (`decode-if-present-nil`), the key (`decode-wrong-key`) and the `try` expression (`decode-error-to-nil`): a call over several lines is mutated when one of its lines changed. Reports never quote a payload; the next step names the inputs to use: a payload with the field set, fields with distinct values, or a payload with the field missing or of the wrong type.

The fixture `Fixtures/Regression/CodableDecoding` checks the verdicts: a test that only decodes lets each change survive, and tests of each value and of the error detect them, with one process per mutant and in a shared process with `--select-tests reach`.

## Statement removal

`side-effect-removal` applies to function calls (with or without `try` / `await`) and to `_ = call`, when they are statements in the body of a function, initializer, accessor or subscript. Statements in closure bodies are left to `closure-statement-removal` (off by default), which takes a closure only when syntax alone shows that it is not a result builder and that the statement is not its value:

- the closure contains a statement that the result-builder transform does not accept or that switches it off (`return`, `guard`, `while`, `repeat`, `defer`, `break`, `continue`), and has two or more statements; or
- it is an argument of a call that is known to take a plain closure: `forEach`, `DispatchQueue.async` / `asyncAfter`, `addOperation`, `UIView.animate`, `performBatchUpdates`, `enumerateAttributes` and the like (a closure of one statement included, since these closures return nothing), or `Task`, `sync`, `withAnimation`, `performAndWait`, `addTask` (two or more statements only, because a single statement could be the closure's value).

Everything else in a closure (`VStack { … }`, `map { transform($0) }`, a closure passed to your own function) is not a candidate. The rules below apply to both operators. When the statement is the only one of a `case` or `default`, which must keep a statement, `apply` writes `break` in its place and the reports say ``replace `…` with `break` `` instead of ``remove `…` ``: the run executes the same, a case that does nothing. Neither applies to:

| Ignore reason | Statement |
|---------------|-----------|
| (not a candidate) | Statements at file top level, and in closure bodies other than those described above; compound assignments such as `i += 1` |
| `result-builder` | Statements inside a result builder: a declaration with an attribute that names a `@resultBuilder` type declared anywhere in the project or whose name ends in `Builder`, and `var body: some …` |
| `implicit-return` | The single expression of a body that returns a value, and the value of each branch when the body is one `switch` / `if` expression (`var title: String { switch self { case .home: text("Home") … } }`) |
| `never-returning` | `fatalError` and the like; functions declared `-> Never` in any file of the project; and any call that a value-returning body ends with on some path (it cannot return, or the original would not compile: this covers a `-> Never` function of another module) |
| `initializer-delegation` | `super.init` / `self.init` |
| `arid-call` | Logging, `layoutIfNeeded` and the like, and your `aridCalls` |
| `synchronization` | `lock`, `unlock`, `signal`, `wait`, `enter`, `leave` |
| `guard-else` | The last statement of a `guard`'s `else` block |

## Positions that are never mutated

A candidate at one of these positions is not turned into a mutant. It is kept in the list of ignored candidates with its reason (`list --show-ignored`; counts per reason in the JSON report's `ignoredByReason`).

| Reason | Position |
|--------|----------|
| `if-config-condition` | The condition of `#if` |
| `inactive-if-config` | A branch of `#if` that the destination of the run does not compile (`#if os(iOS)` in a run on macOS). Decided for `os(…)`, `targetEnvironment(simulator)` / `(macCatalyst)` and `canImport(UIKit)` / `(AppKit)`, combined with `!`, `&&` and `||`; a branch that depends on anything else (`DEBUG`, `arch`, versions, `canImport` of other modules) is mutated as before. `run` takes the platform from `--destination` (with `--runner swiftpm` on Linux, `platform=Linux` for Linux, [usage.md](usage.md#running-the-tests-with-swift-test)), and so does `list --destination`; without one, `list` and `instrument` mutate every branch |
| `macro-expansion` | Arguments and bodies of freestanding macros (`#Predicate`, `#Preview`, `#expect` …) |
| `attribute-argument` | Arguments of attributes (`@Clamped(max: …)`, `@Test(.enabled(if: …))`) |
| `type-context` | Generic `where` clauses, type constraints, inheritance clauses |
| `enum-case` | Raw values and default values of associated values |
| `pattern` | Patterns (`case true:`); the expression of a `where` clause is mutated |
| `key-path` / `inout-argument` | Inside key paths; `&x` |
| `deinit` | The body of `deinit` |
| `operator-declaration` | `precedencegroup` / `operator` declarations |
| `inlinable-body` | Bodies that exist only in the modules that use them, or that are always inlined: `@_alwaysEmitIntoClient`, `@export(implementation)`, `@_transparent`, `@backDeployed`. The bodies of `@inlinable` declarations, and of `@inline(always)` ones that other modules see (`public`, `open`, `package`, also through a `public extension`), are mutated: their switches call the helper through a `@usableFromInline` type ([how-it-works.md](how-it-works.md#one-build-for-all-mutants-mutant-schemata)) |
| `public-default-argument` | Default arguments of `public` functions (they are compiled into the caller) |
| `frozen-property-initializer` | Initial values of stored properties of `@frozen` types |
| `arid-call` / `arid-argument` | Inside calls that are never mutated; arguments such as `animated: true` |
| `constant-condition` | A condition that is itself a Boolean literal (`while true`); changing it alters reachability analysis and can break the build |
| `unfoldable-operators` | Expressions with a custom operator whose precedence is unknown (declared in another module) |
| `optional-chain` | A range whose parentheses would cut an optional chain (`a?.b.c()` wrapped around `b.c()`) |
| `control-flow-expression` | The expression of `return switch …` / `return if …` (an `if` / `switch` expression cannot sit inside a ternary branch) |
| `same-range-as-statement` | An expression mutant whose range equals that of a statement-level mutant |
| `duplicate` | Another operator already makes the same rewrite of the same range |
| `too-many-in-expression` | Beyond the limit per expression (default 12). The diff filter is applied first; within the limit, mutants are picked across operator kinds and from the innermost range outwards |
| `cannot-flatten` | The mutated version cannot be put on one line (multi-line string literals) |
| `disabled-by-comment` | A [disable comment](configuration.md#disable-comments) |
| `excluded-declaration` | Inside a declaration whose name matches [`excludeDeclarations`](configuration.md#xcmutateyml) of the config file |

A file with a parse error is not mutated at all. The tool parses every branch of `#if`, so this includes a file that the compiler accepts because the text it cannot read is in a branch that is never compiled (`#if compiler(>=99)`), and a file that uses syntax newer than the swift-syntax version of the tool. Such a file is named on stderr and in every report (warning `skippedFile`), and a gate does not pass while one exists.

Line endings are kept as they are: files with CRLF or CR line endings, with a byte order mark, or without a final line break are instrumented with the same line numbers as the original.
