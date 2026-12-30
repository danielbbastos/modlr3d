//
//  ToolGlyphs.swift
//  modlr3d
//
//  The one list of tool symbols. The tool pill and the History rows read
//  theirs from here, so a step in History shows the icon its tool's pill
//  did. The palette draws the Modify and Transform tools as
//  `ModifyToolIcon` instead.
//

import Foundation

/// A tool's icon: an SF Symbol, or the custom Offset Face glyph
/// (`SketchToolIcon(kind: .offsetFace)`).
nonisolated enum ToolGlyph: Equatable, Sendable {
    case system(String)
    case offsetFace
}

nonisolated enum ToolGlyphs {
    static let extrude = "arrow.up.to.line"
    /// Push/pull of a cylinder's wall: its diameter.
    static let diameter = "circle.dashed"
    /// The SF Symbol the Offset Face button carries under its custom glyph.
    static let offsetFaceSymbol = "square.3.layers.3d.top.filled"
    static let revolve = "arrow.trianglehead.2.clockwise.rotate.90"
    static let sweep = "scribble.variable"
    static let loft = "square.stack.3d.up"
    static let chamfer = "square.on.circle"
    static let fillet = "circle.circle"
    static let shell = "cube.transparent"
    static let replaceFace = "arrow.up.and.down.square"
    static let deleteFace = "square.slash"
    static let imprint = "square.dashed.inset.filled"
    static let union = "plus.square.on.square"
    static let subtract = "minus.square"
    static let intersect = "square.on.square.intersection.dashed"
    static let mirror = "rectangle.on.rectangle"
    static let pattern = "square.grid.3x3"
    static let move = "arrow.up.and.down.and.arrow.left.and.right"
    static let scale = "arrow.down.left.and.arrow.up.right"
    static let rotate = "arrow.clockwise"
    // No tool button makes these.
    static let primitive = "cube"
    static let draftFace = "triangle.righthalf.filled"
    static let deleteBody = "trash"

    static func boolean(_ kind: BooleanKind) -> String {
        switch kind {
        case .union: return union
        case .subtract: return subtract
        case .intersect: return intersect
        }
    }

    /// The symbol of the tool that makes a step of `kind`, as its pill shows it.
    static func glyph(for kind: FeatureKind) -> ToolGlyph {
        switch kind {
        case .extrude, .draftExtrude: return .system(extrude)
        case .revolve: return .system(revolve)
        case .sweep: return .system(sweep)
        case .loft: return .system(loft)
        case .offsetFace, .blendRadius: return .offsetFace
        case .chamfer: return .system(chamfer)
        case .fillet: return .system(fillet)
        case .shell: return .system(shell)
        case .replaceFace: return .system(replaceFace)
        case .deleteFace: return .system(deleteFace)
        case .imprint: return .system(imprint)
        case let .boolean(kind, _, _, _): return .system(boolean(kind))
        case .mirror: return .system(mirror)
        case .pattern: return .system(pattern)
        case .moveFace: return .system(move)
        case .translate: return .system(move)
        case .scaleFace, .scale: return .system(scale)
        case .rotateFace, .rotateAroundAxis: return .system(rotate)
        case let .pushPull(_, _, mode): return .system(mode == .cylinderRadial ? diameter : extrude)
        case let .transform(_, delta):
            if abs(delta.scale - 1) > 1e-9 { return .system(scale) }
            if abs(abs(delta.rotation.real) - 1) > 1e-9 { return .system(rotate) }
            return .system(move)
        case .primitive: return .system(primitive)
        case .draftFace: return .system(draftFace)
        case .deleteBody: return .system(deleteBody)
        }
    }
}
