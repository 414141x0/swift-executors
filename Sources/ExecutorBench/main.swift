// ExecutorBench/main.swift
// How long tasks take on this executor and on that of the system. Usage: ExecutorBench [part of a name] [how many workers]

import Executors
import Synchronization

func work(_ n: Int) -> UInt64 { var x: UInt64 = 88_172_645_463_325_252; for _ in 0..<n { x ^= x << 13; x ^= x >> 7; x ^= x << 17 }; return x }

@concurrent func fan(_ n: Int, _ size: Int) async -> UInt64 {
    await withTaskGroup(of: UInt64.self) { g in
        for i in 0..<n { g.addTask { work(size + i & 1) } }
        return await g.reduce(0, ^)
    }
}
@concurrent func tree(_ n: Int) async -> Int {
    if n < 2 { return n }
    async let a = tree(n - 1)
    let b = await tree(n - 2)
    return await a + b
}
actor Counter { var n = 0; func up() { n += 1 }; func up(with other: Counter?) async { n += 1; if let other { await other.up(with: nil) } } }
@concurrent func hops(_ n: Int) async -> Int { let a = Counter(), b = Counter(); for _ in 0..<n { await a.up(); await b.up() }; return await a.n + b.n }
@concurrent func crowd(_ tasks: Int, _ n: Int) async -> Int {
    let c = Counter()
    await withDiscardingTaskGroup { g in for _ in 0..<tasks { g.addTask { for _ in 0..<n { await c.up() } } } }
    return await c.n
}
@concurrent func pingPong(_ n: Int) async {
    let (a, toA) = AsyncStream.makeStream(of: Int.self), (b, toB) = AsyncStream.makeStream(of: Int.self)
    async let other: Void = { for await i in a { toB.yield(i) }; toB.finish() }()
    var others = b.makeAsyncIterator()
    for i in 0..<n { toA.yield(i); _ = await others.next() }
    toA.finish()
    await other
}

let only = CommandLine.arguments.dropFirst().first ?? ""
if CommandLine.arguments.count > 2, let n = Int(CommandLine.arguments[2]) { Executors.limit = n }
let all: [(String, @Sendable () async -> Void)] = [
    ("a million empty tasks", { _ = await fan(1_000_000, 0) }),
    ("100,000 tasks of 1 µs", { _ = await fan(100_000, 1_000) }),
    ("1,000 tasks of 100 µs", { _ = await fan(1_000, 100_000) }),
    ("8 tasks of 10 ms", { _ = await fan(8, 10_000_000) }),
    ("fork and join, 1.6 million", { _ = await tree(29) }),
    ("two actors, a million calls", { _ = await hops(500_000) }),
    ("one actor, 64 callers", { _ = await crowd(64, 10_000) }),
    ("there and back, 100,000 times", { await pingPong(100_000) }),
]
func time(_ f: () async -> Void) async -> Double {
    var best = Double.infinity
    for _ in 0..<5 { let d = await ContinuousClock().measure(f); best = min(best, Double(d.components.attoseconds) / 1e15 + Double(d.components.seconds) * 1e3) }
    return best
}
func text(_ v: Double) -> String { String((v * 100).rounded() / 100) }
for (name, f) in all where name.contains(only) {
    Executors.uninstall()
    let system = await time(f)
    Executors.install()
    let ours = await time(f)
    print("\(name): ours \(text(ours)) ms, the system's \(text(system)) ms")
}
print(Executors.counts)
