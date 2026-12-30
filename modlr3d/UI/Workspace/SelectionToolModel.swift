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
    case sketch, text, project, offsetEdge
    case moveRotate
    case extrude, offsetFace, revolve, sweep, loft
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
    var canShellPickedFaces: Bool = false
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

/// Snapshot of an active face or sketch-profile tool driving the Modify submenu.
nonisolated struct FaceSubmenuContext: Equatable, Sendable {
    var hasSourceBody: Bool = false
    var hasSketch: Bool = false
    var isPlanarFace: Bool = false
    var editsStep: Bool = false
    var canOffsetFace: Bool = false
    var canSwitchOne: Bool = false
    var canLoft: Bool = false
    var revolveActive: Bool = false
    var sweepActive: Bool = false
    var totalBodyCount: Int = 0
    var selectionCount: Int = 0
    var canMirror: Bool = false
    var canPatternLinear: Bool = false
    var canPatternCircular: Bool = false
    var canPatternAlongPath: Bool = false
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
            add(.moveRotate)
            add(.planeOffset)
            add(.axisPerpToFace)
            add(.project)
            add(.scale)
            add(.text)
            add(.move)
            add(.rotate)
            if context.canMirror { add(.mirror) }
            if context.totalBodyCount >= 1 {
                add(.split)
                add(.replaceFace)
            }
        } else if hasBodies && !hasPlane && !hasShapes && !hasPickedFaces && !hasPickedEdges {
            // Body(ies) only
            if context.bodyCount == 1 {
                add(.moveRotate)
                add(.scale)
                if context.canMirror { add(.mirror) }
                if context.canPatternLinear { add(.patternLinear) }
                if context.canPatternCircular { add(.patternCircular) }
                add(.fillet)
                add(.chamfer)
                add(.shell)
                add(.split)
                if context.canPatternAlongPath { add(.patternAlongPath) }
                if context.totalBodyCount >= 2 { add(.align) }
                if context.visibleBodyCount >= 2 {
                    add(.union)
                    add(.subtract)
                    add(.intersect)
                }
                add(.visualize)
                add(.newDrawing)
                add(.move)
                add(.rotate)
                add(.imprintEdge)
                add(.replaceFace)
                add(.deleteFace)
            } else {
                add(.moveRotate)
                if context.visibleBodyCount >= 2 {
                    add(.union)
                    add(.subtract)
                    add(.intersect)
                }
                if context.totalBodyCount >= 2 { add(.align) }
                if context.canMirror { add(.mirror) }
                add(.scale)
                if context.canPatternLinear { add(.patternLinear) }
                if context.canPatternCircular { add(.patternCircular) }
                if context.canPatternAlongPath { add(.patternAlongPath) }
                add(.visualize)
                add(.newDrawing)
                add(.move)
                add(.rotate)
            }
        } else if hasShapes && !hasBodies && !hasPlane && !hasPickedFaces && !hasPickedEdges {
            // Shape(s) only
            add(.moveRotate)
            if context.closedShapeCount > 0 {
                if context.closedShapeSketchCount == 1 { add(.extrude) }
                if context.closedShapeCount == 1 {
                    add(.revolve)
                    add(.sweep)
                }
                add(.loft)
            }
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
            if !hasBodies && !hasPlane && !hasShapes && !hasPickedEdges
                && (context.canShellPickedFaces || context.canLoftPickedFaces) {
                if context.canShellPickedFaces { add(.shell) }
                if context.canLoftPickedFaces { add(.loft) }
            } else if hasBodies {
                add(.moveRotate)
                add(.scale)
                if context.canPatternLinear { add(.patternLinear) }
                if context.canPatternCircular { add(.patternCircular) }
                if hasPlane {
                    if context.totalBodyCount >= 2 { add(.align) }
                    if context.canMirror { add(.mirror) }
                    if context.bodyCount == 1 { add(.split) }
                    add(.newDrawing)
                    add(.move)
                    add(.rotate)
                } else {
                    if context.canPatternAlongPath { add(.patternAlongPath) }
                    if context.totalBodyCount >= 2 { add(.align) }
                    if context.bodyCount == 1 && context.closedShapeCount > 0 {
                        add(.split)
                    }
                    if context.bodyCount == 1 && hasShapes {
                        add(.imprintEdge)
                    }
                    if context.canLoftPickedFaces { add(.loft) }
                    add(.newDrawing)
                    add(.move)
                    add(.rotate)
                    if context.canMirror { add(.mirror) }
                }
            } else if hasShapes {
                add(.moveRotate)
                if context.closedShapeCount > 0 {
                    if context.closedShapeSketchCount == 1 { add(.extrude) }
                    if context.closedShapeCount == 1 {
                        add(.revolve)
                        add(.sweep)
                    }
                    add(.loft)
                }
                if context.canMirror { add(.mirror) }
                add(.rotate)
            } else if hasPickedEdges {
                add(.rotate)
                if context.canLoftPickedFaces { add(.loft) }
            } else if context.canLoftPickedFaces {
                add(.loft)
            }
        }

        if let active = context.activeTool {
            add(active)
        }
        return result
    }

    static func faceSubmenuTools(for context: FaceSubmenuContext) -> [SelectionToolKind] {
        var result: [SelectionToolKind] = []
        func add(_ kind: SelectionToolKind) {
            if !result.contains(kind) { result.append(kind) }
        }

        if context.hasSourceBody {
            if context.isPlanarFace { add(.sketch) }
            if context.canOffsetFace { add(.offsetFace) }
            add(.extrude)
            add(.shell)
            if context.isPlanarFace && !context.editsStep { add(.moveRotate) }
            if context.isPlanarFace { add(.planeOffset) }
            add(.fillet)
            add(.chamfer)
            if context.isPlanarFace && !context.editsStep {
                add(.scale)
                add(.rotate)
            }
            if context.isPlanarFace { add(.axisPerpToFace) }
            add(.replaceFace)
            add(.deleteFace)
            if context.selectionCount == 1 { add(.split) }
            if context.canMirror { add(.mirror) }
            if context.canLoft { add(.loft) }
            if context.totalBodyCount >= 2 { add(.align) }
            if context.canPatternLinear { add(.patternLinear) }
            if context.canPatternCircular { add(.patternCircular) }
            if context.canPatternAlongPath { add(.patternAlongPath) }
            add(.visualize)
            if !context.editsStep { add(.move) }
            if context.isPlanarFace {
                add(.offsetEdge)
                add(.project)
            }
            if context.selectionCount == 1 { add(.imprintEdge) }
            if context.isPlanarFace { add(.text) }
        } else {
            add(.extrude)
            if context.canSwitchOne || context.revolveActive { add(.revolve) }
            if context.canSwitchOne || context.sweepActive { add(.sweep) }
            if context.canLoft { add(.loft) }
            if context.hasSketch { add(.sketch) }
            if context.canMirror { add(.mirror) }
            if context.canPatternLinear { add(.patternLinear) }
            if context.canPatternCircular { add(.patternCircular) }
            if context.hasSketch {
                add(.offsetEdge)
                add(.project)
                add(.text)
            }
        }
        return result
    }
}
