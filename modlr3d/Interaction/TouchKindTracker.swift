//
//  TouchKindTracker.swift
//  modlr3d
//
//  What started the touch now in progress: a finger, the Pencil or a
//  pointer. The viewport's own recognizers read `UITouch.type` directly, but
//  SwiftUI's `DragGesture` cannot tell a finger from the Pencil on iOS 17,
//  and the sketch handles (rectangle edge, radius, sketch Move/Rotate) are
//  SwiftUI. A recognizer on the window sees every touch first, records its
//  kind and fails at once, so it never takes a touch from anything else.
//

import UIKit

@MainActor
final class TouchKindTracker: UIGestureRecognizer {
    enum Kind { case finger, pencil, pointer }

    /// The kind of the most recent touch to begin anywhere in the window.
    private(set) static var lastBegan: Kind = .pointer
    /// Called when a Pencil touch begins (marks the Pencil as in use).
    static var onPencil: (() -> Void)?

    private static weak var installedOn: UIWindow?

    /// Attach to `window` once; later calls for the same window do nothing.
    static func install(on window: UIWindow?) {
        guard let window, installedOn !== window else { return }
        let tracker = TouchKindTracker(target: nil, action: nil)
        tracker.cancelsTouchesInView = false
        tracker.delaysTouchesBegan = false
        tracker.delaysTouchesEnded = false
        window.addGestureRecognizer(tracker)
        installedOn = window
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if let touch = touches.first {
            switch touch.type {
            case .pencil:
                Self.lastBegan = .pencil
                Self.onPencil?()
            case .direct:
                Self.lastBegan = .finger
            default:
                Self.lastBegan = .pointer
            }
        }
        state = .failed
    }
}

/// A sketch handle's drag, routed by what is dragging it: once a Pencil has
/// been used, a FINGER on a handle orbits the camera (fingers navigate,
/// the Pencil edits); otherwise the handle edits as before.
/// Decided once per drag, at its first change.
@MainActor
final class FingerOrbitDrag {
    private var decided: Bool?
    private var last: CGSize = .zero
    private var moved = false

    /// True when this drag orbits: the caller skips its own edit.
    func changed(_ translation: CGSize, viewModel: EditorViewModel) -> Bool {
        if decided == nil {
            decided = (viewModel.sawApplePencil || AppSettings.shared.drawWithApplePencilOnly)
                && TouchKindTracker.lastBegan == .finger
            last = .zero
        }
        guard decided == true else { return false }
        if hypot(translation.width, translation.height) > 3 { moved = true }
        let delta = CGSize(width: translation.width - last.width,
                           height: translation.height - last.height)
        last = translation
        viewModel.cameraControl?.orbit(deltaPixels: delta)
        return true
    }

    /// True when the finished drag was an orbit: the caller skips its end.
    /// A finger TAP (no movement) is not an orbit, so a handle's tap action
    /// (Move/Rotate opening its value field) still works by finger.
    func ended() -> Bool {
        defer { decided = nil; last = .zero; moved = false }
        return decided == true && moved
    }
}
