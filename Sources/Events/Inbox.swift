// Events/Inbox.swift
// Who wants to know what, and what they don't know yet.

import CEvents
import Sync
import _Concurrency

/// What the kernel calls something.
struct Place: Hashable, Sendable { var kind: Int32, number: Int32 }

/// What has happened and nobody has asked for, and who waits for something to happen.
final class Inbox: Sendable {
    private struct State {
        var places: [SystemEvents.Source: Place] = [:]
        /// As long as somebody waits, there is nothing here.
        var pending: [SystemEvents.Event] = []
        var waiting: [(number: UInt64, task: CheckedContinuation<SystemEvents.Event?, Never>)] = []
        var number: UInt64 = 0
    }
    private let state = Mutex(State())

    func contains(_ source: SystemEvents.Source) -> Bool { state.withLock { $0.places[source] != nil } }
    var sources: [SystemEvents.Source] { state.withLock { Array($0.places.keys) } }

    func add(_ source: SystemEvents.Source) -> Bool {
        if contains(source) { return true }
        guard let place = Kernel.add(source, self) else { return false }
        // Somebody else may have done the same meanwhile.
        let isFirst = state.withLock { s in if s.places[source] != nil { return false }; s.places[source] = place; return true }
        if !isFirst { Kernel.remove(place, self) }
        return true
    }
    func remove(_ source: SystemEvents.Source) {
        let place = state.withLock { s in s.pending.removeAll { $0.source == source }; return s.places.removeValue(forKey: source) }
        if let place { Kernel.remove(place, self) }
    }
    func removeAll() { for source in sources { remove(source) } }

    func takePending() -> [SystemEvents.Event] { state.withLock { s in let all = s.pending; s.pending = []; return all } }

    /// Something has happened.
    func tell(_ event: SystemEvents.Event) {
        let isOver = if case .exit = event.source { true } else { !event.changes.isDisjoint(with: .gone) }
        let (task, place) = state.withLock { s -> (CheckedContinuation<SystemEvents.Event?, Never>?, Place?) in
            let place = isOver ? s.places.removeValue(forKey: event.source) : nil
            if !s.waiting.isEmpty { return (s.waiting.removeFirst().task, place) }
            if let i = s.pending.firstIndex(where: { $0.source == event.source }) {
                s.pending[i].changes.formUnion(event.changes)
                if case .signal = event.source { s.pending[i].value += event.value } else { s.pending[i].value = event.value }
            } else { s.pending.append(event) }
            return (nil, place)
        }
        if let place { Kernel.remove(place, self) }
        task?.resume(returning: event)
    }

    func next() async -> SystemEvents.Event? {
        let number = state.withLock { $0.number += 1; return $0.number }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { task in
                // It is marked as cancelled before anybody is told, so one of the two sees the other.
                let (isReady, event) = state.withLock { s -> (Bool, SystemEvents.Event?) in
                    if Task.isCancelled { return (true, nil) }
                    if !s.pending.isEmpty { return (true, s.pending.removeFirst()) }
                    s.waiting.append((number, task))
                    return (false, nil)
                }
                if isReady { task.resume(returning: event) }
            }
        } onCancel: {
            state.withLock { s in s.waiting.firstIndex { $0.number == number }.map { s.waiting.remove(at: $0).task } }?.resume(returning: nil)
        }
    }
}

/// The kernel tells of everything once. Here is who wants to know it.
enum Kernel {
    private struct Listener: Sendable { var source: SystemEvents.Source, inbox: Inbox }
    private static let all = Mutex<[Place: [Listener]]>([:])
    private static let isRunning = ev_start()
    /// How many things are watched.
    static var count: Int { all.withLock { $0.count } }

    static func add(_ source: SystemEvents.Source, _ inbox: Inbox) -> Place? {
        guard isRunning else { return nil }
        var changes: UInt32 = 0
        let place: Place
        switch source {
        case .file(let path, let what):
            let file = ev_open(Array(path.utf8).span)
            if file < 0 { return nil }
            place = Place(kind: Int32(ev_file), number: file); changes = what.union(.gone).rawValue
        case .signal(let n): place = Place(kind: Int32(ev_signal), number: n)
        case .exit(let n): place = Place(kind: Int32(ev_exit), number: n)
        case .readable(let n): place = Place(kind: Int32(ev_readable), number: n)
        case .writable(let n): place = Place(kind: Int32(ev_writable), number: n)
        }
        return all.withLock { all in
            if all[place] == nil, !ev_add(place.kind, place.number, changes) {
                if case .file = source { ev_remove(place.kind, place.number) }
                return nil
            }
            all[place, default: []].append(Listener(source: source, inbox: inbox))
            return place
        }
    }
    static func remove(_ place: Place, _ inbox: Inbox) {
        all.withLock { all in
            guard var some = all[place], let i = some.firstIndex(where: { $0.inbox === inbox }) else { return }
            some.remove(at: i)
            all[place] = some.isEmpty ? nil : some
            // Its number may be given to something else afterwards, which is why nobody else may be in here.
            if some.isEmpty { ev_remove(place.kind, place.number) }
        }
    }
    /// What the thread for events does all its life.
    static func work() {
        while true {
            let e = ev_next()
            for l in all.withLock({ $0[Place(kind: e.kind, number: e.number)] }) ?? [] {
                l.inbox.tell(SystemEvents.Event(source: l.source, changes: SystemEvents.Changes(rawValue: e.changes), value: Int(e.value)))
            }
        }
    }
}

// What C calls.
@c(ev_work) public func _workOnEvents() { Kernel.work() }
