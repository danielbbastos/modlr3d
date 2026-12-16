//
//  ToolOptionsModel.swift
//  modlr3d
//
//  The pure decisions behind the Extrude-family tool options: where the
//  options button sits, how the top tool pill wraps, what the pill counts,
//  and which rail rows the Modify submenu lights. Values in, values out, so
//  the unit tests need no view and no document.
//

import CoreGraphics
import Foundation

/// Where the small sliders button that opens the tool options popover sits
/// (Settings ▸ Interface ▸ Modify Tool Settings Location).
nonisolated enum ModifyToolOptionsLocation: String, CaseIterable, Sendable {
    /// Beside the value pill riding the arrow.
    case valuePill
    /// After the active tool's label on the rail.
    case railLabel
    /// In the top tool pill, before Cancel.
    case topPill

    static let `default`: ModifyToolOptionsLocation = .valuePill

    var title: String {
        switch self {
        case .valuePill: L("Value Pill on the Arrow")
        case .railLabel: L("Beside the Tool Label")
        case .topPill: L("Top Tool Pill")
        }
    }

    /// Where the button really goes. The value pill is not always on screen
    /// (no arrow while a sweep path or loft profile is picked, on a curved
    /// region, or during a face move / scale / rotate), and the rail has no
    /// lit row for Offset Plane; the top pill is always there.
    func effective(hasValuePill: Bool, hasActiveRailRow: Bool = true) -> ModifyToolOptionsLocation {
        switch self {
        case .valuePill: hasValuePill ? .valuePill : .topPill
        case .railLabel: hasActiveRailRow ? .railLabel : .topPill
        case .topPill: .topPill
        }
    }
}

/// How the top tool pill's three segments (head: glyph, name, pick count;
/// actions: options, Cancel, Apply; description) share the free width.
nonisolated enum ToolPillLayout {
    enum Arrangement: Equatable, Sendable {
        /// Head and actions on one line, with no description to show.
        case oneLine
        /// Head and actions on the first line, the description beneath.
        case twoLines
        /// Head, actions and description each on a line.
        case threeLines
    }

    /// Chosen from the segments' one-line ("ideal") widths. The description
    /// always has a line of its own under the head and actions (absent when
    /// its width is zero), wrapped to `available` however long; the head and
    /// actions split onto two lines only when they do not fit side by side.
    static func arrangement(available: CGFloat, head: CGFloat, actions: CGFloat,
                            description: CGFloat, spacing: CGFloat = 12) -> Arrangement {
        func row(_ widths: [CGFloat]) -> CGFloat {
            let shown = widths.filter { $0 > 0 }
            return shown.reduce(0, +) + spacing * CGFloat(max(shown.count - 1, 0))
        }
        if row([head, actions]) <= available { return description > 0 ? .twoLines : .oneLine }
        return .threeLines
    }
}

/// What the pill and the rail say about the armed tool and its picks.
nonisolated enum ToolPillText {
    /// "1 face", "3 faces", "1 profile", "2 sections", "3 path segments";
    /// nil when there is nothing to count.
    static func pickCount(offsetFace: Bool, offsetFaceCount: Int, hasSourceBody: Bool,
                          hasSketch: Bool, sweepPathCount: Int, loftProfileCount: Int,
                          isSweep: Bool, isLoft: Bool) -> String? {
        if isLoft {
            return LCount(loftProfileCount, one: "\(loftProfileCount) section",
                          other: "\(loftProfileCount) sections")
        }
        if isSweep {
            return LCount(sweepPathCount, one: "\(sweepPathCount) path segment",
                          other: "\(sweepPathCount) path segments")
        }
        if offsetFace {
            return LCount(offsetFaceCount, one: "\(offsetFaceCount) face", other: "\(offsetFaceCount) faces")
        }
        if hasSourceBody { return L("1 face") }
        if hasSketch { return L("1 profile") }
        return nil
    }
}

/// Which Modify-submenu rows are lit or allowed (the rail that replaces the
/// main one while a tool is armed).
nonisolated enum ToolRailRules {
    /// Where the pill's Cancel goes: back to the plain extrude from a
    /// revolve-axis / sweep-path / loft-profile pick, else the tool closes.
    enum CancelRoute: Equatable, Sendable {
        case revolveAxisPick, sweepPathPick, loftProfilePick, tool
    }

    static func cancelRoute(pickingRevolveAxis: Bool, pickingSweepPath: Bool,
                            pickingLoftProfiles: Bool) -> CancelRoute {
        if pickingRevolveAxis { return .revolveAxisPick }
        if pickingSweepPath { return .sweepPathPick }
        if pickingLoftProfiles { return .loftProfilePick }
        return .tool
    }

    /// Revolve, Sweep, Loft and Helix start from a plain profile extrude:
    /// reachable from it, or from another of their picks (which first
    /// returns to it). A tool already past its pick has no way back.
    static func canSwitchProfileTool(hasSketch: Bool, isExtrudeKind: Bool,
                                     extruding: Bool, picking: Bool) -> Bool {
        hasSketch && ((isExtrudeKind && extruding) || picking)
    }

    /// The armed tool shows the Extrude Distance field (a plain extrude, not
    /// Offset Face, Diameter, a face transform or another tool's pick).
    static func showsExtrudeDistance(isExtrudeKind: Bool, offsetFace: Bool, isDiameter: Bool,
                                     faceTransformActive: Bool, picking: Bool) -> Bool {
        isExtrudeKind && !offsetFace && !isDiameter && !faceTransformActive && !picking
    }

    /// The options button's place when the on-arrow value pill is the
    /// choice: it needs the pill to be drawn right now.
    static func valuePillUsable(toolHasValuePill: Bool, onScreen: Bool) -> Bool {
        toolHasValuePill && onScreen
    }

    /// Extrude is lit for the plain pull, not while Offset Face is on or a
    /// revolve axis / sweep path / loft pick has taken over.
    static func extrudeActive(isExtrudeKind: Bool, offsetFace: Bool, picking: Bool) -> Bool {
        isExtrudeKind && !offsetFace && !picking
    }

    /// Offset Face needs an offsettable face picked (or to be on already).
    static func offsetFaceEnabled(offsetFace: Bool, canOffsetFace: Bool) -> Bool {
        offsetFace || canOffsetFace
    }

    /// The tool's options have something to show: not a face move / scale /
    /// rotate, and not a curved region that cannot be pulled.
    static func hasOptions(faceTransformActive: Bool, curvedRegion: Bool, offsetFace: Bool) -> Bool {
        !faceTransformActive && (!curvedRegion || offsetFace)
    }
}
