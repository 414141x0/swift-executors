@testable import Events
import Foundation
import Testing

/// Events come from the same system, so one after the other.
@Suite(.serialized, .timeLimit(.minutes(1))) struct EventsTests {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("events-\(UUID().uuidString)").path
    init() throws { try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true) }

    /// The next event, unless it takes too long.
    func next(_ events: SystemEvents) async -> SystemEvents.Event? {
        await withTaskGroup(of: SystemEvents.Event?.self) { g in
            g.addTask { await events.next() }
            g.addTask { try? await Task.sleep(for: .seconds(5)); return nil }
            defer { g.cancelAll() }
            return await g.next() ?? nil
        }
    }

    @Test func `files and folders tell what happens to them, and are left when they are gone`() async throws {
        let path = folder + "/a", events = SystemEvents()
        #expect(!events.add(.file(path)) && events.add(.file(folder)))
        try "one".write(toFile: path, atomically: false, encoding: .utf8)
        let first = try #require(await next(events))
        #expect(first.source == .file(folder) && first.changes.contains(.written))
        #expect(events.add(.file(path)) && events.add(.file(path)) && events.sources.count == 2)
        events.remove(.file(folder))
        let file = try #require(FileHandle(forWritingAtPath: path))
        try file.write(contentsOf: Data("three".utf8))
        let second = try #require(await next(events))
        #expect(second.source == .file(path) && second.changes.contains(.written) && events.contains(.file(path)))
        try FileManager.default.removeItem(atPath: path)
        var third = try #require(await next(events))
        while !third.changes.contains(.deleted) { third = try #require(await next(events)) }
        #expect(!events.contains(.file(path)) && events.sources.isEmpty)
    }
    @Test func `what nobody has asked for comes together`() async throws {
        let events = try #require(SystemEvents(.signal(SIGUSR1))), other = try #require(SystemEvents(.signal(SIGUSR1)))
        for _ in 0..<3 { kill(getpid(), SIGUSR1); usleep(20_000) }
        #expect(await next(events)?.value == 3)
        // Everybody who wants to know is told.
        #expect(await next(other)?.value == 3)
        #expect(events.takePending().isEmpty && events.add(.signal(SIGUSR2)))
        for s in [SIGUSR2, SIGUSR1, SIGUSR2] { kill(getpid(), s); usleep(20_000) }
        #expect(events.takePending().map { $0.value } == [2, 1] && events.takePending().isEmpty)
        #expect(await next(other)?.value == 1)
        async let later = next(events)
        try await Task.sleep(for: .milliseconds(20))
        kill(getpid(), SIGUSR1)
        #expect(await later?.value == 1)
    }
    @Test func `processes say what they ended with`() async throws {
        for (command, status) in [("sleep 0.1; exit 7", 7), ("sleep 0.1; kill -9 $$", -9)] {
            var id = pid_t(), arguments: [UnsafeMutablePointer<CChar>?] = [strdup("sh"), strdup("-c"), strdup(command), nil]
            defer { for a in arguments { free(a) } }
            #expect(posix_spawn(&id, "/bin/sh", nil, nil, &arguments, nil) == 0)
            let events = try #require(SystemEvents(.exit(of: id)))
            #expect(await next(events)?.value == status && !events.contains(.exit(of: id)))
            waitpid(id, nil, 0)
            #expect(!events.add(.exit(of: id)))
        }
        var id = pid_t(), arguments: [UnsafeMutablePointer<CChar>?] = [strdup("sleep"), strdup("0.1"), nil]
        defer { for a in arguments { free(a) } }
        #expect(posix_spawn(&id, "/bin/sleep", nil, nil, &arguments, nil) == 0)
        #expect(await SystemEvents.first(of: .exit(of: id))?.value == 0)
        waitpid(id, nil, 0)
        // Somebody else's process can be watched as well.
        #expect(SystemEvents(.exit(of: getppid())) != nil)
    }
    @Test func `pipes say how much there is to read`() async throws {
        let pipe = Pipe(), source = SystemEvents.Source.readable(pipe.fileHandleForReading.fileDescriptor), events = try #require(SystemEvents(source))
        try pipe.fileHandleForWriting.write(contentsOf: Data(count: 100))
        #expect(await next(events)?.value == 100)
        try pipe.fileHandleForWriting.write(contentsOf: Data(count: 20))
        #expect(await next(events)?.value == 120)
    }
    @Test func `a task that is cancelled doesn't wait, and nothing is lost by it`() async throws {
        let events = try #require(SystemEvents(.signal(SIGUSR2)))
        let task = Task { await events.next() == nil }
        try await Task.sleep(for: .milliseconds(20))
        task.cancel()
        #expect(await task.value)
        // Neither does one that was cancelled before it asked.
        let late = Task { try? await Task.sleep(for: .seconds(100)); return await events.next() == nil }
        late.cancel()
        #expect(await late.value)
        kill(getpid(), SIGUSR2)
        #expect(await next(events)?.value == 1)
        // A loop ends the same way.
        let loop = Task { var n = 0; for await _ in events { n += 1 }; return n }
        kill(getpid(), SIGUSR2)
        try await Task.sleep(for: .milliseconds(50))
        loop.cancel()
        #expect(await loop.value == 1)
    }
    @Test func `nobody watches when nobody listens`() async throws {
        #expect(Kernel.count == 0)
        do {
            let a = try #require(SystemEvents(.file(folder))), b = try #require(SystemEvents(.signal(SIGUSR1)))
            #expect(Kernel.count == 2 && a.contains(.file(folder)) && b.contains(.signal(SIGUSR1)))
        }
        #expect(Kernel.count == 0)
        // The signal does what it did before.
        var now = sigaction()
        sigaction(SIGUSR1, nil, &now)
        #expect(now.__sigaction_u.__sa_handler == nil)
    }
}
