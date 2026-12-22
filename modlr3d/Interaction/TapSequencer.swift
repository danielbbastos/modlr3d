//
//  TapSequencer.swift
//  modlr3d
//
//  Tells single taps from double-taps without losing any. A single-tap
//  recognizer that requires a double-tap recognizer to fail drops a tap that
//  lands while it is still waiting for that failure: quick taps in different
//  places (sketch points 0.4 s apart) went missing. Here every tap is
//  recognized at once and this decides what it was. Pure value; the gesture
//  controller owns the timer.
//

import CoreGraphics
import Foundation

nonisolated struct TapSequencer {

    struct Tap: Equatable {
        var point: CGPoint
        var time: TimeInterval
        var byFinger: Bool
        var shift: Bool
        /// An Apple Pencil, not a finger or a pointer.
        var byPencil: Bool = false
    }

    enum Event: Equatable {
        case single(Tap)
        /// At the first tap's point.
        case double(Tap)
    }

    /// Longest gap between two taps that still makes a double-tap.
    var interval: TimeInterval = 0.35
    /// Farthest apart, in points, two taps of a double-tap may land.
    var slop: CGFloat = 44

    private(set) var pending: Tap?
    private var pendingAlreadyEmitted = false
    /// Bumped with each new pending tap, so a stale timer flushes nothing.
    private(set) var generation = 0

    /// A tap was recognized. Returns what to deliver now; when `pending` is
    /// set afterwards, call `flush(generation:)` after `interval`.
    /// When `emitSingleImmediately` is true, a lone tap is emitted as `.single`
    /// right away (no double-tap wait) while still remaining eligible to pair
    /// with a follow-up tap into `.double`.
    mutating func tap(_ tap: Tap, emitSingleImmediately: Bool = false) -> [Event] {
        if let first = pending {
            if tap.time - first.time <= interval,
               hypot(tap.point.x - first.point.x, tap.point.y - first.point.y) <= slop {
                pending = nil
                pendingAlreadyEmitted = false
                var both = first
                both.byFinger = first.byFinger && tap.byFinger
                both.byPencil = first.byPencil && tap.byPencil
                return [.double(both)]
            }
            var events: [Event] = pendingAlreadyEmitted ? [] : [.single(first)]
            pending = tap
            pendingAlreadyEmitted = emitSingleImmediately
            generation += 1
            if emitSingleImmediately { events.append(.single(tap)) }
            return events
        }
        pending = tap
        pendingAlreadyEmitted = emitSingleImmediately
        generation += 1
        return emitSingleImmediately ? [.single(tap)] : []
    }

    /// The double-tap window closed: the pending tap was a single tap.
    mutating func flush(generation: Int) -> [Event] {
        guard generation == self.generation, let first = pending else { return [] }
        let alreadyEmitted = pendingAlreadyEmitted
        pending = nil
        pendingAlreadyEmitted = false
        return alreadyEmitted ? [] : [.single(first)]
    }
}
