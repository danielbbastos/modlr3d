//
//  ViewportGestureController.swift
//  modlr3d
//
//  Owns all viewport gesture recognizers and routes them. Navigation rules:
//
//  - Two-finger pan and pinch ALWAYS navigate, in every mode.
//  - One-finger (finger, not Pencil) drag: mode-dependent; orbit by default.
//  - Pencil never orbits — it draws (sketch mode) or precision-selects.
//    Pencil drags reach the delegate (sketch strokes, pulls); if unclaimed
//    they do nothing rather than falling back to orbit.
//

import Foundation
import UIKit
import MetalKit

@MainActor
protocol ViewportGestureDelegate: AnyObject {
    func gestureTapped(at point: CGPoint)
    /// A tap with Shift held or not (Selection Extension, spec §8.1), and
    /// what made it: a finger and the Pencil have different jobs.
    func gestureTapped(at point: CGPoint, shift: Bool, input: TapInputKind)
    func gestureDoubleTapped(at point: CGPoint, input: TapInputKind)
    /// Offered the one-finger drag at `.began`. Return true to claim it
    /// (gizmo drag, sketch stroke); false lets the camera orbit. `isPencil`
    /// distinguishes an Apple Pencil stroke from a finger so sketch mode can
    /// route drawing to the Pencil and navigation to the finger.
    /// `isFinger`: a direct touch (not the Pencil, not a mouse/trackpad
    /// pointer) — once a Pencil has been used, only a finger is held to
    /// navigation.
    func gestureDragBegan(at point: CGPoint, isPencil: Bool, isFinger: Bool) -> Bool
    func gestureDragChanged(at point: CGPoint)
    func gestureDragEnded(at point: CGPoint)
    /// Press-and-hold (spec §8.2–8.3). Asked when a held touch would arm:
    /// false leaves the touch to the other recognizers (a tool's drag).
    func gestureHoldShouldBegin(at point: CGPoint, isFinger: Bool) -> Bool
    /// The hold armed: show that a drag now draws a selection marquee.
    func gestureHoldArmed(at point: CGPoint)
    /// The held touch moved past `HoldSelectTracker.dragThreshold`: a marquee
    /// from `start` (where the hold armed) to `point`.
    func gestureHoldDragChanged(from start: CGPoint, to point: CGPoint)
    /// Lifted: `dragged` finishes the marquee; otherwise it was a plain
    /// hold, which is Select Through (every body under the point).
    func gestureHoldEnded(at point: CGPoint, dragged: Bool, shiftHeld: Bool)
    /// The system took the touch away: drop the ring and any marquee.
    func gestureHoldCancelled()
    /// Pointer / Apple-Pencil hover moved to `point` (no touch down). Drives
    /// tap-built Line/Rectangle/Arc previews. `nil` point = hover ended.
    func gestureHovered(at point: CGPoint?)
    /// The Apple Pencil's double-tap (or squeeze) gesture fired.
    func gesturePencilDoubleTapped()
    /// Whether pointer clicks should fire `.single` immediately without
    /// waiting out the double-tap window (used outside sketch mode and
    /// Pattern – Linear).
    var gesturePrefersImmediatePointerClick: Bool { get }
    /// Whether a tap at `point`, in the window, is on a control drawn over the
    /// viewport: SwiftUI can hand the canvas a touch its button takes too.
    func gestureTapIsOnControl(at point: CGPoint) -> Bool
}

extension ViewportGestureDelegate {
    func gestureTapIsOnControl(at point: CGPoint) -> Bool { false }
    var gesturePrefersImmediatePointerClick: Bool { false }
}

/// What made a tap. Each has a different job: a finger navigates
/// (a double-tap sketches), the Pencil selects; a mouse or trackpad click
/// selects like the Pencil and keeps the desktop's double-click rules.
nonisolated enum TapInputKind: Equatable, Sendable {
    case finger, pencil, pointer

    init(_ tap: TapSequencer.Tap) {
        self = tap.byPencil ? .pencil : tap.byFinger ? .finger : .pointer
    }
}

final class ViewportGestureController: NSObject {
    weak var view: MTKView?
    weak var renderer: Renderer?
    weak var delegate: ViewportGestureDelegate?

    /// Fired whenever a navigation gesture moved the camera (orbit/pan/zoom).
    var cameraChanged: (() -> Void)?

    private var lastPanLocation: CGPoint = .zero
    private var lastTwoFingerLocation: CGPoint = .zero
    private var twoFingerPan = TwoFingerPanTracker()
    private weak var orbitRecognizer: UIPanGestureRecognizer?
    /// Set in shouldReceive: the one-finger drag is being driven by the Pencil.
    private var orbitTouchIsPencil = false
    /// Set in shouldReceive: the one-finger drag is a direct finger touch.
    private var orbitTouchIsFinger = false
    private weak var tapRecognizer: UITapGestureRecognizer?
    private weak var holdRecognizer: UILongPressGestureRecognizer?
    private var holdIsFinger = false
    /// The press-and-hold in progress (armed or drawing its marquee).
    private var hold: HoldSelectTracker?
    /// Set in shouldReceive: the tap is being made with a finger / a Pencil.
    private var tapIsFinger = false
    private var tapIsPencil = false
    /// Sorts taps into single and double without dropping any.
    private var taps = TapSequencer()
    /// Where the one-finger touch actually LANDED, captured in shouldReceive
    /// before the pan recognizer has moved its threshold. See `handleOrbit`.
    private var orbitTouchDown: CGPoint?

    func attach(to view: MTKView, renderer: Renderer) {
        self.view = view
        self.renderer = renderer

        let orbit = UIPanGestureRecognizer(target: self, action: #selector(handleOrbit(_:)))
        orbit.minimumNumberOfTouches = 1
        orbit.maximumNumberOfTouches = 1
        orbit.allowedTouchTypes = [
            NSNumber(value: UITouch.TouchType.direct.rawValue),
            NSNumber(value: UITouch.TouchType.pencil.rawValue),
        ]
        orbit.delegate = self
        orbitRecognizer = orbit
        view.addGestureRecognizer(orbit)

        let twoFingerPan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        twoFingerPan.minimumNumberOfTouches = 2
        twoFingerPan.maximumNumberOfTouches = 2
        twoFingerPan.delegate = self
        view.addGestureRecognizer(twoFingerPan)

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.delegate = self
        view.addGestureRecognizer(pinch)

        // One tap recognizer; `TapSequencer` tells a double-tap from two
        // single taps. A single tap that required a double-tap recognizer to
        // fail dropped the next tap if it landed during that wait.
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.delegate = self
        tapRecognizer = tap
        view.addGestureRecognizer(tap)

        // Press-and-hold (spec §8.2–8.3): a touch held still arms a marquee
        // (the Select tool's drag, without the tool); lifting without moving
        // is Select Through. It arms before the pan's movement threshold, so
        // ordinary drags stay unaffected.
        let longPress = UILongPressGestureRecognizer(
            target: self, action: #selector(handleLongPress(_:))
        )
        longPress.delegate = self
        holdRecognizer = longPress
        view.addGestureRecognizer(longPress)

        // Pointer / Pencil hover: tap-built Line/Rectangle/Arc previews
        // (trackpad, mouse, or M2+ Pencil hover). Touch-only devices simply
        // never fire it — tap-to-place still works without a preview.
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
        view.addGestureRecognizer(hover)

        // Mouse wheel (discrete scroll) zooms, honouring Settings ▸ Reverse
        // Scroll Direction; a trackpad's two-finger scroll (continuous) pans,
        // like two fingers on the glass. Neither takes touches.
        let wheel = UIPanGestureRecognizer(target: self, action: #selector(handleWheel(_:)))
        wheel.allowedScrollTypesMask = .discrete
        wheel.maximumNumberOfTouches = 0
        view.addGestureRecognizer(wheel)
        let scrollPan = UIPanGestureRecognizer(target: self, action: #selector(handleScrollPan(_:)))
        scrollPan.allowedScrollTypesMask = .continuous
        scrollPan.maximumNumberOfTouches = 0
        view.addGestureRecognizer(scrollPan)

        // Right / middle mouse drags navigate per Settings ▸ Navigation Preset.
        // Pan recognizers can't require a button, so this one reads the
        // buttons as it begins and steps aside for a primary-button drag.
        let mouseDrag = UIPanGestureRecognizer(target: self, action: #selector(handleMouseNavigation(_:)))
        mouseDrag.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        view.addGestureRecognizer(mouseDrag)

        // Apple Pencil double-tap / squeeze (Pencil 2 / Pro): a quick undo, the
        // "fix that" shortcut without reaching for the toolbar.
        let pencil = UIPencilInteraction()
        pencil.delegate = self
        view.addInteraction(pencil)
    }

    private func redraw() {
        view?.setNeedsDisplay()
    }

    // MARK: - Interactive (continuous) rendering

    /// The viewport renders on-demand (paused + setNeedsDisplay) when idle, but
    /// that adds a frame-plus of input-to-photon latency that reads as a
    /// "sluggish" drag. While any gesture is live we un-pause the view so it
    /// renders every display refresh; a depth counter keeps it un-paused until
    /// the LAST overlapping gesture ends (pinch + two-finger pan overlap).
    ///
    /// While un-paused the view must NOT also redraw on `setNeedsDisplay`
    /// (#139). Every input step calls it, and with both switches on each of
    /// those drew a second frame inside the same refresh: the display link's
    /// draw and Core Animation's. The extra one waits in
    /// `MTKView.currentDrawable` for a free drawable — sampled on an
    /// extrude-arrow drag, 42 % of the main thread's time, which is what made
    /// the drag sticky (inputs handled 100–700 ms late). The display link
    /// already shows the newest state every refresh, so those requests are
    /// simply dropped until the gesture ends.
    private var interactiveDepth = 0
    private func beginInteractive() {
        interactiveDepth += 1
        if interactiveDepth == 1 {
            view?.enableSetNeedsDisplay = false
            view?.isPaused = false
        }
    }
    private func endInteractive() {
        interactiveDepth = max(0, interactiveDepth - 1)
        if interactiveDepth == 0 {
            view?.isPaused = true
            view?.enableSetNeedsDisplay = true
            view?.setNeedsDisplay()   // one settled frame after the gesture
        }
    }

    // MARK: - Handlers

    private var dragClaimed = false

    @objc private func handleOrbit(_ gesture: UIPanGestureRecognizer) {
        guard let view, let renderer else { return }
        let location = gesture.location(in: view)
        switch gesture.state {
        case .began:
            beginInteractive()
            // A pan recognizer begins only after the finger has travelled its
            // ~10 pt threshold, and `location` is where the finger is THEN —
            // so every sketch stroke used to anchor up to 10 pt (0.7 mm at a
            // part-sized zoom, several mm zoomed out) away from the point the
            // user actually touched: a circle's centre, a rectangle's first
            // corner, a line's start all drifted in the direction of the drag.
            // `translation` is the movement since touch-down, so subtracting
            // it recovers the touch-down point exactly. The first `.changed`
            // then carries the finger from there to wherever it is now.
            // `translation` should recover that point, but on the simulator's
            // injected touches it read zero at `.began` (the circle still
            // landed 1 mm downstream), so the touch-down captured by
            // `shouldReceive` is the primary source and the subtraction the
            // fallback.
            let translation = gesture.translation(in: view)
            let start = orbitTouchDown
                ?? CGPoint(x: location.x - translation.x, y: location.y - translation.y)
            orbitTouchDown = nil
            lastPanLocation = start
            dragClaimed = delegate?.gestureDragBegan(at: start, isPencil: orbitTouchIsPencil,
                                                     isFinger: orbitTouchIsFinger) ?? false
            if dragClaimed, start != location {
                delegate?.gestureDragChanged(at: location)
                redraw()
            }
        case .changed:
            if dragClaimed {
                delegate?.gestureDragChanged(at: location)
                redraw()
            } else if orbitTouchIsPencil {
                // Pencil never orbits (spec §7.1) — unclaimed pencil drags
                // are dropped instead of moving the camera.
            } else {
                let delta = CGSize(
                    width: location.x - lastPanLocation.x,
                    height: location.y - lastPanLocation.y
                )
                lastPanLocation = location
                renderer.camera.orbit(deltaPixels: delta, viewportSize: view.bounds.size)
                redraw()
                cameraChanged?()
            }
        case .ended, .cancelled, .failed:
            if dragClaimed {
                delegate?.gestureDragEnded(at: location)
                dragClaimed = false
                redraw()
            }
            endInteractive()
        default:
            break
        }
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard let view, let renderer else { return }
        let location = gesture.location(in: view)
        switch gesture.state {
        case .began:
            beginInteractive()
            twoFingerPan.begin(at: location, touches: gesture.numberOfTouches)
        case .changed:
            // See `TwoFingerPanTracker`: a finger lifting or landing moves
            // the centroid, not the hand, so it must not move the camera.
            guard let delta = twoFingerPan.move(to: location, touches: gesture.numberOfTouches) else { return }
            renderer.camera.pan(deltaPixels: delta, viewportSize: view.bounds.size)
            redraw()
            cameraChanged?()
        case .ended, .cancelled, .failed:
            twoFingerPan.end()
            endInteractive()
        default:
            break
        }
    }

    // MARK: Mouse wheel, trackpad scroll, mouse-button navigation

    private var lastScrollTranslation: CGPoint = .zero
    private var mouseNavigationAction: NavigationPreset.Action = .pan
    private var mouseNavigating = false

    @objc private func handleWheel(_ gesture: UIPanGestureRecognizer) {
        guard let view, let renderer else { return }
        let translation = gesture.translation(in: view)
        switch gesture.state {
        case .began:
            lastScrollTranslation = translation
        case .changed:
            let dy = translation.y - lastScrollTranslation.y
            lastScrollTranslation = translation
            let direction: CGFloat = AppSettings.shared.reverseZoom ? -1 : 1
            renderer.camera.zoom(
                scale: Float(exp(dy * 0.01 * direction)),
                around: gesture.location(in: view),
                viewportSize: view.bounds.size,
                centerOffset: renderer.centerOffset
            )
            redraw()
            cameraChanged?()
        default:
            break
        }
    }

    @objc private func handleScrollPan(_ gesture: UIPanGestureRecognizer) {
        guard let view, let renderer else { return }
        let translation = gesture.translation(in: view)
        switch gesture.state {
        case .began:
            beginInteractive()
            lastScrollTranslation = translation
        case .changed:
            let delta = CGSize(width: translation.x - lastScrollTranslation.x,
                               height: translation.y - lastScrollTranslation.y)
            lastScrollTranslation = translation
            renderer.camera.pan(deltaPixels: delta, viewportSize: view.bounds.size)
            redraw()
            cameraChanged?()
        case .ended, .cancelled, .failed:
            endInteractive()
        default:
            break
        }
    }

    @objc private func handleMouseNavigation(_ gesture: UIPanGestureRecognizer) {
        guard let view, let renderer else { return }
        let location = gesture.location(in: view)
        switch gesture.state {
        case .began:
            let mask = gesture.buttonMask
            let button: NavigationPreset.Button
            if mask.contains(.secondary) {
                button = .secondary
            } else if mask.contains(.button(3)) {
                button = .middle
            } else {
                // A primary-button drag draws, picks or orbits elsewhere.
                gesture.isEnabled = false
                gesture.isEnabled = true
                return
            }
            beginInteractive()
            mouseNavigating = true
            lastTwoFingerLocation = location
            mouseNavigationAction = AppSettings.shared.navigationPreset.action(
                for: button,
                shift: gesture.modifierFlags.contains(.shift),
                control: gesture.modifierFlags.contains(.control))
        case .changed:
            guard mouseNavigating else { return }
            let delta = CGSize(width: location.x - lastTwoFingerLocation.x,
                               height: location.y - lastTwoFingerLocation.y)
            lastTwoFingerLocation = location
            switch mouseNavigationAction {
            case .orbit: renderer.camera.orbit(deltaPixels: delta, viewportSize: view.bounds.size)
            case .pan: renderer.camera.pan(deltaPixels: delta, viewportSize: view.bounds.size)
            }
            redraw()
            cameraChanged?()
        case .ended, .cancelled, .failed:
            guard mouseNavigating else { return }
            mouseNavigating = false
            endInteractive()
        default:
            break
        }
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        guard let view, let renderer else { return }
        switch gesture.state {
        case .began:
            beginInteractive()
        case .changed:
            renderer.camera.zoom(
                scale: Float(gesture.scale),
                around: gesture.location(in: view),
                viewportSize: view.bounds.size,
                centerOffset: renderer.centerOffset
            )
            gesture.scale = 1
            redraw()
            cameraChanged?()
        case .ended, .cancelled, .failed:
            endInteractive()
        default:
            break
        }
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard let view, delegate?.gestureTapIsOnControl(at: gesture.location(in: nil)) != true else { return }
        // Shift-click (Selection Extension, spec §8.1) — a hardware keyboard
        // or the Mac; a bare finger tap never carries it.
        let tap = TapSequencer.Tap(
            point: gesture.location(in: view), time: CACurrentMediaTime(),
            byFinger: tapIsFinger, shift: gesture.modifierFlags.contains(.shift),
            byPencil: tapIsPencil)
        let input = TapInputKind(tap)
        let immediate = input == .pointer && (delegate?.gesturePrefersImmediatePointerClick ?? false)
        deliver(taps.tap(tap, emitSingleImmediately: immediate))
        guard taps.pending != nil else { return }
        // Not a double-tap once the window closes: deliver it as a single tap.
        let generation = taps.generation
        DispatchQueue.main.asyncAfter(deadline: .now() + taps.interval) { [weak self] in
            guard let self else { return }
            self.deliver(self.taps.flush(generation: generation))
        }
    }

    private func deliver(_ events: [TapSequencer.Event]) {
        for event in events {
            switch event {
            case .single(let tap):
                delegate?.gestureTapped(at: tap.point, shift: tap.shift, input: TapInputKind(tap))
            case .double(let tap):
                delegate?.gestureDoubleTapped(at: tap.point, input: TapInputKind(tap))
            }
        }
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard let view else { return }
        let location = gesture.location(in: view)
        switch gesture.state {
        case .began:
            hold = HoldSelectTracker(start: location)
            delegate?.gestureHoldArmed(at: location)
        case .changed:
            guard var tracker = hold else { return }
            if tracker.move(to: location) {
                delegate?.gestureHoldDragChanged(from: tracker.start, to: location)
            }
            hold = tracker
        case .ended:
            guard let tracker = hold else { return }
            hold = nil
            delegate?.gestureHoldEnded(
                at: location, dragged: tracker.isDragging,
                shiftHeld: gesture.modifierFlags.contains(.shift))
            redraw()
        case .cancelled, .failed:
            guard hold != nil else { return }
            hold = nil
            delegate?.gestureHoldCancelled()
        default:
            break
        }
    }

    @objc private func handleHover(_ gesture: UIHoverGestureRecognizer) {
        guard let view else { return }
        switch gesture.state {
        case .began, .changed:
            delegate?.gestureHovered(at: gesture.location(in: view))
        case .ended, .cancelled, .failed:
            delegate?.gestureHovered(at: nil)
        default:
            break
        }
    }
}

extension ViewportGestureController: UIGestureRecognizerDelegate {
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        // Two-finger pan and pinch combine into a single pan+zoom feel.
        // (The one-finger orbit recognizer never runs simultaneously: it is
        // single-touch, so the pinch cannot coexist with it.)
        (gestureRecognizer is UIPinchGestureRecognizer && otherGestureRecognizer is UIPanGestureRecognizer)
            || (gestureRecognizer is UIPanGestureRecognizer && otherGestureRecognizer is UIPinchGestureRecognizer)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        // Hold-to-select only where selecting is what a touch does; inside a
        // tool (sketching, extruding…) a pause before a drag stays the
        // tool's drag.
        guard gestureRecognizer === holdRecognizer, let view else { return true }
        return delegate?.gestureHoldShouldBegin(
            at: gestureRecognizer.location(in: view), isFinger: holdIsFinger) ?? false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch
    ) -> Bool {
        if touch.type == .pencil, !AppSettings.shared.applePencilSeen {
            AppSettings.shared.applePencilSeen = true
        }
        if gestureRecognizer === orbitRecognizer {
            orbitTouchIsPencil = touch.type == .pencil
            orbitTouchIsFinger = touch.type == .direct
            if let view { orbitTouchDown = touch.location(in: view) }
        }
        if gestureRecognizer === holdRecognizer {
            #if targetEnvironment(macCatalyst)
            holdIsFinger = false
            #else
            holdIsFinger = touch.type == .direct
            #endif
        }
        if gestureRecognizer === tapRecognizer {
            #if targetEnvironment(macCatalyst)
            tapIsFinger = false // the Mac reports mouse clicks as direct touches
            tapIsPencil = false
            #else
            tapIsFinger = touch.type == .direct
            tapIsPencil = touch.type == .pencil
            #endif
        }
        return true
    }
}

extension ViewportGestureController: UIPencilInteractionDelegate {
    func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        delegate?.gesturePencilDoubleTapped()
    }
}
