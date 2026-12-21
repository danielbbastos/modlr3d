//
//  PreviewJobQueue.swift
//  modlr3d
//
//  Latest-wins scheduling for the live tool previews that run the kernel
//  off the main actor (face push/pull, Offset Face, fillet/chamfer), and the
//  lock that keeps their OCCT work from overlapping the main actor's.
//

import Foundation
import os

/// Cancellation flag shared between the main actor and a detached kernel task.
nonisolated final class CancelToken: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: false)
    let occtToken = OCCTCancelToken()
    var isCancelled: Bool {
        get { state.withLock { $0 } }
        set {
            state.withLock { $0 = newValue }
            if newValue { occtToken.cancel() }
        }
    }
}

/// Shared state machine for tools whose live previews and commits run off
/// the main actor (Offset Face, Push/Pull, Face-Prism Extrude, Blend, and
/// Shell). Tracks drag settling, deferred commit-on-idle, and detached commit
/// cancellation.
nonisolated struct ToolPreviewSession<Input: Equatable> {
    private(set) var isSettlingDrag = false
    private(set) var isComputingCommit = false
    private(set) var latestRequestInput: Input?
    private(set) var pendingCommitInput: Input?
    private(set) var commitToken: CancelToken?

    init() {}

    mutating func noteSubmitted(_ input: Input) {
        latestRequestInput = input
    }

    mutating func clearLatestRequest() {
        latestRequestInput = nil
    }

    mutating func beginSettlingDrag() {
        isSettlingDrag = true
    }

    mutating func endSettlingDrag() {
        isSettlingDrag = false
    }

    /// Defer the commit until the preview queue goes idle so it can reuse or
    /// act on the result of the in-flight request for `input`.
    mutating func deferCommitUntilIdle(_ input: Input) {
        pendingCommitInput = input
        isComputingCommit = true
        commitToken = CancelToken()
    }

    /// Begin a detached off-main commit build and return its cancellation token.
    mutating func beginDetachedCommit() -> CancelToken {
        latestRequestInput = nil
        isSettlingDrag = false
        pendingCommitInput = nil
        let token = CancelToken()
        commitToken = token
        isComputingCommit = true
        return token
    }

    /// Complete a detached commit for `token`. Returns false if it was cancelled
    /// or superseded by a newer commit.
    mutating func finishDetachedCommit(_ token: CancelToken) -> Bool {
        guard !token.isCancelled, commitToken === token else { return false }
        isComputingCommit = false
        commitToken = nil
        return true
    }

    /// Consume deferred commit state when the preview queue becomes idle,
    /// returning the pending commit input (if any).
    mutating func consumePendingCommit() -> Input? {
        let commitInput = pendingCommitInput
        if commitInput != nil {
            pendingCommitInput = nil
            isComputingCommit = false
            commitToken = nil
        }
        return commitInput
    }

    /// Abandon an in-flight or waiting commit without blocking.
    mutating func abandonCommit() {
        commitToken?.isCancelled = true
        commitToken = nil
        pendingCommitInput = nil
        isComputingCommit = false
    }
}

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
/// - `discardAll` (cancel, commit, a tap or a push/pull or face-prism
///   typed value computed on the spot, or an Offset Face typed value about
///   to be submitted) drops the waiting request and makes the running
///   job's result stale.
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
/// serialised. The main actor takes this gate around its own synchronous
/// preview kernel calls. Recursive, so a gated helper may call another.
/// Background jobs (Offset Face, Push/Pull, Face-Prism Extrude, Blend,
/// Shell, Booleans, and exact-metrics warming) instead build on a private
/// deep copy of their source and hold the gate only for that one copy (which
/// reads the live body), so draining waits for at most a copy, never for a
/// kernel build.
///
/// Before the main actor computes on the spot, commits or closes a tool it
/// calls `revokeAndDrain()`. A job is started from the main actor but its
/// detached body takes the lock only later, so draining alone could let a
/// job that had not reached the lock yet run beside the commit. Each job
/// therefore carries the `ticket()` it was started with, and `run(_:_:)`
/// skips the body once that ticket has been revoked. A job that already
/// holds the lock is waited for.
nonisolated enum PreviewKernelGate {
    private static let lock = NSRecursiveLock()

    /// The current ticket generation, behind its own lock so taking a
    /// ticket on the main actor never waits for a running job.
    private final class Generation: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt64 = 0
        private var token = OCCTCancelToken()
        func read() -> (generation: UInt64, cancelToken: OCCTCancelToken) {
            lock.lock()
            defer { lock.unlock() }
            return (value, token)
        }
        func bump() {
            lock.lock()
            value &+= 1
            let prior = token
            token = OCCTCancelToken()
            lock.unlock()
            prior.cancel()
        }
    }
    private static let generation = Generation()

    /// What a background job was started under; revoked by `revokeAndDrain`.
    struct Ticket: Sendable, Equatable {
        fileprivate let generation: UInt64
        let cancelToken: OCCTCancelToken

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.generation == rhs.generation
        }
    }

    static func ticket() -> Ticket {
        let current = generation.read()
        return Ticket(generation: current.generation, cancelToken: current.cancelToken)
    }

    /// Whether `ticket` is still unrevoked (never blocks).
    static func isCurrent(_ ticket: Ticket) -> Bool {
        ticket.generation == generation.read().generation
    }

    static func run<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// `body` under the lock, or nil without running it when `ticket` was
    /// revoked before the lock was reached. A nil ticket always runs.
    static func run<T>(_ ticket: Ticket?, _ body: () throws -> T) rethrows -> T? {
        lock.lock()
        defer { lock.unlock() }
        if let ticket, ticket.generation != generation.read().generation { return nil }
        return try body()
    }

    /// Revoke every ticket handed out so far, then wait for the job that
    /// holds the lock now (if any) to finish. Afterwards no job started
    /// before this call touches the kernel.
    static func revokeAndDrain() {
        revoke()
        run {}
    }

    /// Revoke every ticket handed out so far without waiting: a job that has
    /// not reached the lock yet builds nothing; one that holds it finishes
    /// in the background. Never blocks, so the main actor may call it; work
    /// the caller then starts under `run` queues behind the running job.
    static func revoke() {
        generation.bump()
    }
}
