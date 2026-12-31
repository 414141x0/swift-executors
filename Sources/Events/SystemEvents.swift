// Events/SystemEvents.swift
// What happens outside of the program.

import CEvents
import Sync
public import _Concurrency

/// Tells when files change, signals come, processes end, or something can be read.
///
///     let events = SystemEvents()
///     events.add(.file("/Library/Fonts"))
///     for await event in events { … }
///
/// Nothing runs until something happens. What happens while nobody asks is kept, but only once for each source, so it never piles up: the changes come together, and
/// signals are counted.
public final class SystemEvents: AsyncSequence, Sendable {
    public enum Source: Hashable, Sendable {
        /// A file or folder. A folder changes when something is added to it or taken away, but not when something below it changes.
        ///
        /// It is watched until it is deleted or gets another name. Add it again for what comes to its place.
        case file(String, Changes = .contents)
        /// As long as somebody waits for it, the signal doesn't do what it does otherwise, such as end the program.
        case signal(Int32)
        /// The end of a process, by its number. Processes that are over can't be added.
        case exit(of: Int32)
        /// Whether something new can be read from a file, a pipe or a socket, or there is room to write.
        case readable(Int32), writable(Int32)

        /// Names of files are bytes, so two that only look the same are two.
        public static func == (a: Source, b: Source) -> Bool {
            switch (a, b) {
            case (.file(let p, let x), .file(let q, let y)): x == y && p.utf8.elementsEqual(q.utf8)
            case (.signal(let x), .signal(let y)), (.exit(let x), .exit(let y)), (.readable(let x), .readable(let y)), (.writable(let x), .writable(let y)): x == y
            default: false
            }
        }
        public func hash(into h: inout Hasher) {
            switch self {
            case .file(let path, let changes): h.combine(changes.rawValue); for b in path.utf8 { h.combine(b) }
            case .signal(let n): h.combine(1); h.combine(n)
            case .exit(let n): h.combine(2); h.combine(n)
            case .readable(let n): h.combine(3); h.combine(n)
            case .writable(let n): h.combine(4); h.combine(n)
            }
        }
    }
    public struct Changes: OptionSet, Hashable, Sendable {
        public let rawValue: UInt32
        public init(rawValue: UInt32) { self.rawValue = rawValue }
        public static let deleted = Changes(rawValue: 1), written = Changes(rawValue: 2), extended = Changes(rawValue: 4), attributes = Changes(rawValue: 8)
        /// How many names it has, or how many folders are in it.
        public static let links = Changes(rawValue: 16)
        public static let renamed = Changes(rawValue: 32), revoked = Changes(rawValue: 64)
        /// All but the attributes.
        public static let contents: Changes = [.deleted, .written, .extended, .links, .renamed, .revoked]
        /// It isn't there any more, at least not by this name.
        public static let gone: Changes = [.deleted, .renamed, .revoked]
    }
    public struct Event: Sendable {
        public var source: Source
        /// What has happened to a file since the last time.
        public var changes: Changes
        /// How many signals came, how many bytes can be read or written, or what a process of ours ended with. A signal that ended it is less than 0.
        public var value: Int
    }

    private let inbox = Inbox()

    public init() {}
    /// Watches one thing. Returns `nil` if that isn't there.
    public convenience init?(_ source: Source) { self.init(); if !add(source) { return nil } }
    deinit { inbox.removeAll() }

    /// Tells about this as well.
    /// - Returns: Whether it is there. If so, nothing that happens from now on goes unnoticed.
    @discardableResult public func add(_ source: Source) -> Bool { inbox.add(source) }
    public func remove(_ source: Source) { inbox.remove(source) }
    /// Whether it tells about this. It stops by itself when a file is gone or a process is over.
    public func contains(_ source: Source) -> Bool { inbox.contains(source) }
    /// Everything it tells about.
    public var sources: [Source] { inbox.sources }

    /// Waits for one event. Returns `nil` if the task is cancelled.
    public func next() async -> Event? { await inbox.next() }
    /// All that has happened already and nobody has asked for, without waiting. For whoever looks at everything anyway, however much of it has changed.
    @discardableResult public func takePending() -> [Event] { inbox.takePending() }
    /// Waits for something to happen once. Returns `nil` if it isn't there, or if the task is cancelled.
    ///
    ///     let status = await SystemEvents.first(of: .exit(of: process))?.value
    public static func first(of source: Source) async -> Event? { await SystemEvents(source)?.next() }

    public struct Iterator: AsyncIteratorProtocol {
        let events: SystemEvents
        public func next() async -> Event? { await events.next() }
        public func next(isolation: isolated (any Actor)?) async -> Event? { await events.next() }
    }
    public func makeAsyncIterator() -> Iterator { Iterator(events: self) }
}
