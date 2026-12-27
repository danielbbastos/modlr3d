//
//  SelectionToolModel.swift
//  modlr3d
//
//  Pure-value rules for the contextual left tool rail when bodies, sketch
//  shapes, construction planes, or mixed combinations are selected in model
//  mode.
//

import Foundation

/// Tools that can appear on the contextual selection rail, ordered by
/// priority in `SelectionToolRules`.
nonisolated enum SelectionToolKind: String, CaseIterable, Hashable, Sendable {
    case sketch, text
    case extrude, revolve, sweep, loft
    case move, scale, rotate, mirror, align, split
    case patternLinear, patternCircular, patternAlongPath
    case fillet, chamfer, shell, replaceFace, deleteFace, imprintEdge
    case union, subtract, intersect
    case axisPerpToFace, axisTwoPlanes, axisAlongEdge
    case planeOffset, planeParallelToFace, planeMidplane
    case planePerpToEdge, planeThroughEdgeAtAngle, planeOnCurve
    case visualize, newDrawing
}

/// Snapshot of the current model-mode selection and document state used by
/// `SelectionToolRules`.
nonisolated struct SelectionToolContext: Equatable, Sendable {
    var bodyCount: Int = 0
    var totalBodyCount: Int = 0
    var visibleBodyCount: Int = 0
    var planeCount: Int = 0
    var sketchEntityCount: Int = 0
    var closedShapeSketchCount: Int = 0
    var closedShapeCount: Int = 0
    var hasSingleSketchLine: Bool = false
    var hasSingleSketchCurve: Bool = false
    var pickedEdgeCount: Int = 0
    var pickedFaceCount: Int = 0
    var canLoftPickedFaces: Bool = false
    var canMirror: Bool = false
    var canPatternLinear: Bool = false
    var canPatternCircular: Bool = false
    var canPatternAlongPath: Bool = false
    var activeTool: SelectionToolKind? = nil

    var hasSelection: Bool {
        bodyCount > 0 || planeCount > 0 || sketchEntityCount > 0
            || pickedEdgeCount > 0 || pickedFaceCount > 0 || activeTool != nil
    }
}

/// Pure rules deciding which tools appear on the contextual selection rail
/// and in what priority order.
nonisolated enum SelectionToolRules {
    static func tools(for context: SelectionToolContext) -> [SelectionToolKind] {
        guard context.hasSelection else { return [] }

        var result: [SelectionToolKind] = []
        func add(_ kind: SelectionToolKind) {
            if !result.contains(kind) { result.append(kind) }
        }

        let hasBodies = context.bodyCount > 0
        let hasPlane = context.planeCount > 0
        let hasShapes = context.sketchEntityCount > 0
        let hasPickedFaces = context.pickedFaceCount > 0
        let hasPickedEdges = context.pickedEdgeCount > 0

        if hasPlane && !hasBodies && !hasShapes && !hasPickedFaces && !hasPickedEdges {
            // Plane only
            add(.sketch)
            add(.axisPerpToFace)
            add(.planeOffset)
            add(.text)
            add(.planeParallelToFace)
            add(.planeMidplane)
            add(.axisTwoPlanes)
        } else if hasBodies && !hasPlane && !hasShapes && !hasPickedFaces && !hasPickedEdges {
            // Body(ies) only
            add(.scale)
            if context.canPatternLinear { add(.patternLinear) }
            if context.canPatternCircular { add(.patternCircular) }
            if context.canPatternAlongPath { add(.patternAlongPath) }
            if context.totalBodyCount >= 2 { add(.align) }
            if context.bodyCount == 1 {
                add(.fillet)
                add(.chamfer)
                add(.shell)
            }
            add(.visualize)
            add(.newDrawing)
            add(.move)
            add(.rotate)
            if context.canMirror { add(.mirror) }
            if context.visibleBodyCount >= 2 {
                add(.union)
                add(.subtract)
                add(.intersect)
            }
            if context.bodyCount == 1 {
                add(.split)
                add(.imprintEdge)
                add(.replaceFace)
                add(.deleteFace)
            }
        } else if hasShapes && !hasBodies && !hasPlane && !hasPickedFaces && !hasPickedEdges {
            // Shape(s) only
            if context.closedShapeCount > 0 {
                if context.closedShapeSketchCount == 1 { add(.extrude) }
                if context.closedShapeCount == 1 {
                    add(.revolve)
                    add(.sweep)
                }
                add(.loft)
            }
            add(.move)
            add(.rotate)
            if context.canMirror { add(.mirror) }
            if context.hasSingleSketchLine {
                add(.axisAlongEdge)
                add(.planePerpToEdge)
                add(.planeThroughEdgeAtAngle)
            }
            if context.hasSingleSketchCurve {
                add(.planeOnCurve)
            }
        } else {
            // Mixed selections
            if context.canLoftPickedFaces && !hasBodies && !hasPlane && !hasShapes && !hasPickedEdges {
                add(.loft)
            } else if hasBodies {
                add(.scale)
                if context.canPatternLinear { add(.patternLinear) }
                if context.canPatternCircular { add(.patternCircular) }
                if context.canPatternAlongPath && !hasPlane { add(.patternAlongPath) }
                if context.totalBodyCount >= 2 { add(.align) }
                if context.canMirror { add(.mirror) }
                if context.bodyCount == 1 && (hasPlane || context.closedShapeCount > 0) {
                    add(.split)
                }
                if context.bodyCount == 1 && hasShapes && !hasPlane {
                    add(.imprintEdge)
                }
                if context.canLoftPickedFaces { add(.loft) }
                add(.newDrawing)
                add(.move)
                add(.rotate)
            } else if hasShapes {
                if context.closedShapeCount > 0 {
                    if context.closedShapeSketchCount == 1 { add(.extrude) }
                    if context.closedShapeCount == 1 {
                        add(.revolve)
                        add(.sweep)
                    }
                    add(.loft)
                }
                add(.move)
                add(.rotate)
                if context.canMirror { add(.mirror) }
            } else if context.canLoftPickedFaces {
                add(.loft)
            }
        }

        if let active = context.activeTool {
            add(active)
        }
        return result
    }
}
