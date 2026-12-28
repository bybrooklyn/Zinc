---
name: swift
description: Swift 6 code, data-race errors (Sendable, actor isolation), Package.swift and Swift Testing. Use before writing or fixing .swift files.
---
# Swift 6

Read the first line of Package.swift (`// swift-tools-version: 6.x`) and `swift --version`. In language mode 6 a possible data race is a compile error.

## 1. Shared state

```swift
// WRONG: var count = 0   (a mutable global is an error)
let limit = 10                          // a constant is fine
struct App { @MainActor static var title = "a" } // or tie it to an actor

actor Counter {
    private var n = 0
    func add() -> Int { n += 1; return n }
}

struct Point: Sendable { var x: Int }    // values of Sendable parts may cross tasks

let c = Counter()
let got = await c.add()                  // actor calls from outside need await
assert(got == 1 && limit == 10)
App.title = "b"                          // top-level code is on the main actor
```

## 2. Tasks

```swift
func double(_ x: Int) async -> Int { x * 2 }

let both = await withTaskGroup(of: Int.self) { group in
    for i in 1...2 { group.addTask { await double(i) } }
    var sum = 0
    for await v in group { sum += v }    // do not mutate a captured var inside the tasks
    return sum
}
async let a = double(1)
async let b = double(2)
let pair = await a + b
assert(both == 6 && pair == 6)
```

## 3. Fixing concurrency errors

- "sending ... risks causing data races" or "non-Sendable": make the type a `struct` with Sendable parts, or an `actor`, or keep the whole use on one actor.
- "main actor-isolated property can not be referenced": `await` it, or mark the caller `@MainActor`.
- Do not silence with `@unchecked Sendable` or `nonisolated(unsafe)` unless a lock really guards the data.
- Since 6.2 `@concurrent` puts an async function off the caller's actor; a package may also default everything to the main actor (`defaultIsolation`). Check Package.swift before judging an error.

## 4. Errors and optionals

```swift
enum ParseError: Error { case empty }

func parse(_ s: String) throws(ParseError) -> Int {   // typed throws, 6.0
    guard let n = Int(s) else { throw .empty }
    return n
}

do {
    _ = try parse("")
    assertionFailure("should throw")
} catch {
    assert(error == .empty)             // `error` has the type ParseError
}
let maybe: Int? = Int("4")
if let maybe { assert(maybe == 4) }      // short form of `if let maybe = maybe`
let word = if maybe == nil { "none" } else { "some" }
assert(word == "some")
```

No `!` or `try!` on input from outside. Use `guard ... else`.

## 5. Build and test

- `swift build`, `swift test --filter name`, `swift package resolve`
- New tests use Swift Testing: `import Testing`, `@Test func adds() { #expect(1 + 1 == 2) }`, `try #require(optional)`; `@Test(arguments: [1, 2])` for cases. Keep XCTest where the project has it.
- Read the first `error:` and the `note:` lines under it: they name the value that crosses actors.
