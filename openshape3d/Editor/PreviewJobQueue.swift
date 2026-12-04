//
//  PreviewJobQueue.swift
//  openshape3d
//
//  Latest-wins scheduling for the live tool previews that run the kernel
//  off the main actor (face push/pull, Offset Face, fillet/chamfer), and the
//  lock that keeps their OCCT work from overlapping the main actor's.
//

import Foundation

/// Which preview requests run, and which results are shown, while a drag
/// asks for a new one on every touch-move. A pure value: the editor owns
/// one per tool and runs the jobs it hands out.
///
/// - At most one job runs; one more waits. A newer request replaces the
///   waiting one, so a fast drag never queues up stale sizes.
/// - A finished job is shown only if nothing newer has been shown and
///   nothing since its request was discarded. A job whose request a newer
///   one has already overtaken IS shown when nothing newer is up yet: a
///   drag always has a newer request waiting, and holding every result back
///   until the finger stopped would freeze the preview for the whole drag.
/// - `discardAll` (cancel, commit, a tap or typed value computed on the
///   spot) drops the waiting request and makes the running job's result
///   stale.
nonisolated struct PreviewJobQueue<Request> {
    struct Job {
        let id: UInt64
        let request: Request
    }

    private(set) var lastIssued: UInt64 = 0
    /// The job running now, if any.
    private(set) var running: UInt64?
    /// The request waiting for the running job to finish.
    private(set) var waiting: Job?
    private var lastShown: UInt64 = 0
    private var discardedThrough: UInt64 = 0

    init() {}

    /// Nothing running and nothing waiting.
    var isIdle: Bool { running == nil && waiting == nil }

    /// True while the screen may lag the newest request: one is running or
    /// waiting, or the newest issued was never shown.
    var isBehind: Bool { !isIdle || (lastIssued > lastShown && lastIssued > discardedThrough) }

    /// A new request. Returns the job to start now, or nil when one is
    /// already running (the request then waits, replacing any older waiter).
    mutating func submit(_ request: Request) -> Job? {
        lastIssued &+= 1
        let job = Job(id: lastIssued, request: request)
        if running == nil {
            running = job.id
            return job
        }
        waiting = job
        return nil
    }

    /// The running job `id` finished. `show` says whether to publish its
    /// result; `next` is the waiting job to start now (it becomes running).
    mutating func finish(_ id: UInt64) -> (show: Bool, next: Job?) {
        let show = id > discardedThrough && id > lastShown
        if show { lastShown = id }
        if running == id { running = nil }
        guard running == nil, let next = waiting else { return (show, nil) }
        waiting = nil
        running = next.id
        return (show, next)
    }

    /// Drop the waiting request and make every result issued so far stale.
    /// The running job (if any) still has to finish and call `finish`.
    mutating func discardAll() {
        waiting = nil
        discardedThrough = lastIssued
    }
}

/// Serialises the previews' background OCCT work with the main actor's.
///
/// `BRepHandle`'s caveat: OCCT shapes are not deeply immutable (meshing
/// writes triangulations into shared `TShape`s, and a preview result shares
/// the untouched faces of its source), so every access to handles must be
/// serialised. A background preview job holds this lock for its whole
/// kernel call and mesh; the main actor takes it around its own preview and
/// commit kernel calls, and `drain()`s before history work. A job only ever
/// starts from the main actor, so once the main actor has passed the lock,
/// no job runs again until it yields. Recursive, so a gated helper may call
/// another.
nonisolated enum PreviewKernelGate {
    private static let lock = NSRecursiveLock()

    static func run<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// Wait for the background job running now (if any) to finish.
    static func drain() { run {} }
}
