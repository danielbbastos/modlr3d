//
//  PathPatternStateTests.swift
//  modlr3dTests
//
//  Pure-value unit tests for PathPatternState, PathPatternChain, PathPatternText,
//  PatternPath arc-length sampling & RMF parallel transport, PatternKit
//  pathTransforms (Spacing/Total, open extrapolation, closed wrapping, Uniform
//  vs Follow Path, Reverse Direction), PatternSpec Codable round-trip, and
//  AgentExec alongPath parsing.
//

import XCTest
import simd
@testable import modlr3d

final class PathPatternStateTests: XCTestCase {

    private func linePiece(_ a: SIMD3<Double>, _ b: SIMD3<Double>, id: UUID = UUID()) -> PathPatternPiece {
        let seg = SweepPathSegment(shape: .line, points: [a, b])
        return PathPatternPiece(
            source: .sketchEntity(SketchID(), entity: id, side: 0),
            label: "Line",
            segments: [seg],
            displayPolyline: [a, b])
    }

    // MARK: - Opening & State Rules

    func testOpeningDefaults() {
        let a = BodyID()
        let state = PathPatternState.opening(sources: [a], center: SIMD3(5, 0, 0))
        XCTAssertEqual(state.sources, [a])
        XCTAssertEqual(state.sourcesCenter, SIMD3(5, 0, 0))
        XCTAssertEqual(state.pickMode, .path)
        XCTAssertEqual(state.distanceType, .spacing)
        XCTAssertEqual(state.spacing, 0)
        XCTAssertEqual(state.count, 1)
        XCTAssertFalse(state.rotateInstances, "Uniform is the default orientation")
        XCTAssertFalse(state.reverseDirection)
        XCTAssertFalse(state.hasValidPath)
        XCTAssertFalse(state.canApply)
        XCTAssertEqual(state.status, .needsPath)
    }

    func testDragBumpsQuantityAndAppliesInSpacingMode() {
        let a = BodyID()
        var state = PathPatternState.opening(sources: [a], center: .zero)
        state.togglePathPiece(linePiece(.zero, SIMD3(100, 0, 0)))
        XCTAssertTrue(state.hasValidPath)
        XCTAssertEqual(state.pathLength, 100, accuracy: 1e-6)
        XCTAssertEqual(state.status, .needsQuantity)

        state.beginDrag(resting: 25)
        XCTAssertEqual(state.count, 3)
        XCTAssertEqual(state.spacing, 25, accuracy: 1e-9)
        XCTAssertTrue(state.canApply)
        XCTAssertEqual(state.status, .ready(bodies: 3))

        state.setSpacing(0)
        XCTAssertFalse(state.canApply)
        XCTAssertEqual(state.status, .needsDistance)

        // Negative spacing clamps to 0.
        state.setSpacing(-15)
        XCTAssertEqual(state.spacing, 0)
    }

    func testSwitchingToTotalBumpsQuantityAndPreservesSpacingOnReturn() {
        let a = BodyID()
        var state = PathPatternState.opening(sources: [a], center: .zero)
        state.togglePathPiece(linePiece(.zero, SIMD3(100, 0, 0)))

        // Switching from 1× Spacing directly to Total bumps to 3× so copies appear immediately.
        state.setDistanceType(.total)
        XCTAssertEqual(state.distanceType, .total)
        XCTAssertEqual(state.count, 3)
        XCTAssertTrue(state.canApply)
        XCTAssertEqual(state.status, .ready(bodies: 3))

        // Switching back to Spacing when spacing was 0 derives spacing from path length (100 / 2 = 50).
        state.setDistanceType(.spacing)
        XCTAssertEqual(state.spacing, 50, accuracy: 1e-6)
        XCTAssertTrue(state.canApply)

        // Switching to Total and back to Spacing preserves an explicit non-zero spacing.
        state.setSpacing(30)
        state.setDistanceType(.total)
        state.setCount(6)
        state.setDistanceType(.spacing)
        XCTAssertEqual(state.spacing, 30, accuracy: 1e-9)
        XCTAssertEqual(state.count, 6)
    }

    // MARK: - Path Chaining & Validation

    func testOutOfOrderPickingDetectsGapThenValidatesWhenClosed() {
        let a = BodyID()
        var state = PathPatternState.opening(sources: [a], center: .zero)
        let p1 = linePiece(SIMD3(0, 0, 0), SIMD3(10, 0, 0))
        let p2 = linePiece(SIMD3(10, 0, 0), SIMD3(20, 0, 0))
        let p3 = linePiece(SIMD3(20, 0, 0), SIMD3(30, 0, 0))

        state.togglePathPiece(p1)
        XCTAssertTrue(state.hasValidPath)
        XCTAssertEqual(state.pathLength, 10, accuracy: 1e-6)

        // Skipping p2 creates a gap — p3 stays in pathPieces so tapping p2 closes it.
        state.togglePathPiece(p3)
        XCTAssertTrue(state.pathInvalid)
        XCTAssertFalse(state.hasValidPath)
        XCTAssertEqual(state.status, .invalidPath)
        XCTAssertEqual(state.pathPieces.count, 2)

        // Closing the gap validates the whole 30 mm chain in order.
        state.togglePathPiece(p2)
        XCTAssertFalse(state.pathInvalid)
        XCTAssertTrue(state.hasValidPath)
        XCTAssertEqual(state.pathLength, 30, accuracy: 1e-6)
        XCTAssertEqual(state.resolvedPath.first?.start ?? .zero, SIMD3(0, 0, 0))
        XCTAssertEqual(state.resolvedPath.last?.end ?? .zero, SIMD3(30, 0, 0))

        // Re-tapping p2 removes it and flags the gap again.
        state.togglePathPiece(p2)
        XCTAssertTrue(state.pathInvalid)
        XCTAssertEqual(state.pathPieces.count, 2)
    }

    func testBranchingChainIsRejected() {
        let a = BodyID()
        var state = PathPatternState.opening(sources: [a], center: .zero)
        let p1 = linePiece(SIMD3(0, 0, 0), SIMD3(10, 0, 0))
        let p2 = linePiece(SIMD3(10, 0, 0), SIMD3(20, 0, 0))
        let branch = linePiece(SIMD3(10, 0, 0), SIMD3(10, 10, 0))

        state.togglePathPiece(p1)
        state.togglePathPiece(p2)
        XCTAssertTrue(state.hasValidPath)

        state.togglePathPiece(branch)
        XCTAssertTrue(state.pathInvalid)
        XCTAssertFalse(state.hasValidPath)
        XCTAssertEqual(state.status, .invalidPath)
    }

    func testOpenChainAutoOrientsTowardSourcesCenter() {
        let seg = linePiece(SIMD3(0, 0, 0), SIMD3(50, 0, 0))
        // Source sits near (50, 0, 0) -> chain should orient from 50 toward 0.
        var state = PathPatternState.opening(sources: [BodyID()], center: SIMD3(48, 2, 0))
        state.togglePathPiece(seg)
        XCTAssertTrue(state.hasValidPath)
        XCTAssertEqual(state.resolvedPath[0].start.x, 50, accuracy: 1e-6)
        XCTAssertEqual(state.resolvedPath[0].end.x, 0, accuracy: 1e-6)
        XCTAssertEqual(state.initialTangent?.x ?? 0, -1, accuracy: 1e-6)

        // Reverse Direction flips initial tangent back to +X.
        state.setReverseDirection(true)
        XCTAssertEqual(state.initialTangent?.x ?? 0, 1, accuracy: 1e-6)
        XCTAssertEqual(state.pathStartPoint?.x ?? -1, 0, accuracy: 1e-6)
    }

    func testArrowStartPointAndTangentStayOnPathPlaneWhenSourceIsOffset() {
        // Path lies on XZ ground plane (y = 0) while source body centre floats at y = 25.
        let r = 15.0
        let rim = (0...32).map { i -> SIMD3<Double> in
            let a = Double(i) / 32.0 * 2 * .pi
            return SIMD3(r * cos(a), 0, r * sin(a))
        }
        guard let segs = PathPatternChain.segments(fromBodyEdge: rim) else {
            return XCTFail("Expected circular body edge segments")
        }
        let piece = PathPatternPiece(
            source: .bodyEdge(BodyID(), points: rim),
            label: "Edge",
            segments: segs,
            displayPolyline: PathPatternChain.displayPolyline(of: segs))

        var state = PathPatternState.opening(sources: [BodyID()], center: SIMD3(0, 25, 0))
        state.togglePathPiece(piece)
        guard let start = state.pathStartPoint, let tangent = state.initialTangent else {
            return XCTFail("Expected valid start point and tangent")
        }
        // Start point lies strictly on y = 0 (path plane), not lifted to source centre (y = 25).
        XCTAssertEqual(start.y, 0, accuracy: 1e-6)
        XCTAssertEqual(hypot(start.x, start.z), r, accuracy: 1e-4)
        // Tangent lies strictly in y = 0 plane and is perpendicular to radial vector at start point.
        XCTAssertEqual(tangent.y, 0, accuracy: 1e-6)
        XCTAssertEqual(simd_dot(SIMD3(start.x, 0, start.z), tangent), 0, accuracy: 1e-4)

        // Reverse Direction keeps startPoint on y = 0 and flips tangent 180° in the same plane.
        state.setReverseDirection(true)
        XCTAssertEqual(state.pathStartPoint?.y ?? 99, 0, accuracy: 1e-6)
        XCTAssertEqual(simd_distance(state.initialTangent ?? .zero, -tangent), 0, accuracy: 1e-4)
    }

    func testClosedLoopSketchCircleAndRestartNearSource() {
        let plane = SketchPlane(origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0))
        let circle = SketchEntity.circle(id: UUID(), center: .zero, radius: 10)
        guard let segs = PathPatternChain.segments(of: circle, exact: nil, side: 0, in: plane) else {
            return XCTFail("Expected segments for circle")
        }
        XCTAssertEqual(segs.count, 2)
        let piece = PathPatternPiece(
            source: .sketchEntity(SketchID(), entity: circle.id, side: 0),
            label: "Circle",
            segments: segs,
            displayPolyline: PathPatternChain.displayPolyline(of: segs))

        // Body sits near (0, 10, 0) (top of circle) -> closed loop restarts near (0, 10, 0).
        var state = PathPatternState.opening(sources: [BodyID()], center: SIMD3(0, 10, 0))
        state.togglePathPiece(piece)
        XCTAssertTrue(state.hasValidPath)
        XCTAssertTrue(state.isPathClosed)
        XCTAssertEqual(state.pathLength, 2 * .pi * 10, accuracy: 0.05)
        XCTAssertEqual(simd_distance(state.resolvedPath[0].start, SIMD3(0, 10, 0)), 0, accuracy: 1e-3)
    }

    func testBodyEdgeCircularFitAndStraightDetection() {
        // Straight body edge.
        let straight = PathPatternChain.segments(fromBodyEdge: [
            SIMD3(0, 0, 0), SIMD3(5, 0, 0), SIMD3(10, 0, 0),
        ])
        XCTAssertEqual(straight?.count, 1)
        XCTAssertEqual(straight?[0].shape, .line)

        // Closed circular rim on XZ plane (radius 20).
        let r = 20.0
        let rim = (0...32).map { i -> SIMD3<Double> in
            let a = Double(i) / 32.0 * 2 * .pi
            return SIMD3(r * cos(a), 5, r * sin(a))
        }
        let fitted = PathPatternChain.segments(fromBodyEdge: rim)
        XCTAssertEqual(fitted?.count, 2)
        XCTAssertEqual(fitted?[0].shape, .arc)
        XCTAssertEqual(fitted?[1].shape, .arc)
        let path = PatternPath(segments: fitted ?? [])
        XCTAssertNotNil(path)
        XCTAssertTrue(path?.isClosed ?? false)
        XCTAssertEqual(path?.totalLength ?? 0, 2 * .pi * r, accuracy: 0.05)
    }

    // MARK: - PatternKit.pathTransforms Math

    func testTotalDistributionOpenVsClosed() {
        // Open 100 mm line, 5× Total -> 0, 25, 50, 75, 100.
        let line = [SweepPathSegment(shape: .line, points: [SIMD3(0, 0, 0), SIMD3(100, 0, 0)])]
        let open = PatternKit.pathTransforms(
            segments: line, count: 5, distanceType: .total, rotateInstances: false)
        XCTAssertEqual(open.count, 5)
        XCTAssertEqual(open[0], .identity)
        for (i, t) in open.enumerated() {
            XCTAssertEqual(t.translation.x, Double(i) * 25, accuracy: 1e-6)
            XCTAssertEqual(t.translation.y, 0, accuracy: 1e-6)
        }

        // Closed square perimeter (4 × 10 = 40 mm), 4× Total -> 0, 10, 20, 30 (last doesn't collide with first).
        let square = [
            SweepPathSegment(shape: .line, points: [SIMD3(0, 0, 0), SIMD3(10, 0, 0)]),
            SweepPathSegment(shape: .line, points: [SIMD3(10, 0, 0), SIMD3(10, 10, 0)]),
            SweepPathSegment(shape: .line, points: [SIMD3(10, 10, 0), SIMD3(0, 10, 0)]),
            SweepPathSegment(shape: .line, points: [SIMD3(0, 10, 0), SIMD3(0, 0, 0)]),
        ]
        let closed = PatternKit.pathTransforms(
            segments: square, count: 4, distanceType: .total, rotateInstances: false)
        XCTAssertEqual(closed.count, 4)
        XCTAssertEqual(closed[0], .identity)
        XCTAssertEqual(simd_distance(closed[1].translation, SIMD3(10, 0, 0)), 0, accuracy: 1e-6)
        XCTAssertEqual(simd_distance(closed[2].translation, SIMD3(10, 10, 0)), 0, accuracy: 1e-6)
        XCTAssertEqual(simd_distance(closed[3].translation, SIMD3(0, 10, 0)), 0, accuracy: 1e-6)
    }

    func testSpacingExtrapolatesPastOpenArcEnd() {
        // Quarter arc in XY plane: radius 10, center (0, 10, 0), from (0,0,0) tangent +X to (10,10,0) tangent +Y.
        let r = 10.0
        let arcLen = r * .pi / 2
        let mid = SIMD3(r * sin(.pi / 4), r - r * cos(.pi / 4), 0)
        let arc = [SweepPathSegment(shape: .arc, points: [SIMD3(0, 0, 0), mid, SIMD3(r, r, 0)])]

        // Spacing = arcLen + 5 -> copy 1 lands 5 mm past (10, 10, 0) along +Y tangent: (10, 15, 0)!
        let spacing = arcLen + 5
        let uniform = PatternKit.pathTransforms(
            segments: arc, count: 3, distanceType: .spacing, spacing: spacing, rotateInstances: false)
        XCTAssertEqual(uniform[0], .identity)
        XCTAssertEqual(uniform[1].translation.x, 10, accuracy: 0.05)
        XCTAssertEqual(uniform[1].translation.y, 15, accuracy: 0.05)
        XCTAssertEqual(uniform[2].translation.x, 10, accuracy: 0.05)
        XCTAssertEqual(uniform[2].translation.y, 10 + (2 * spacing - arcLen), accuracy: 0.05)

        // Follow Path holds the +90° end tangent rotation for extrapolated copies.
        let follow = PatternKit.pathTransforms(
            segments: arc, count: 3, distanceType: .spacing, spacing: spacing,
            rotateInstances: true, referencePoint: .zero)
        let dir1 = follow[1].rotation.act(SIMD3(1, 0, 0))
        let dir2 = follow[2].rotation.act(SIMD3(1, 0, 0))
        XCTAssertEqual(simd_distance(dir1, SIMD3(0, 1, 0)), 0, accuracy: 1e-3)
        XCTAssertEqual(simd_distance(dir2, SIMD3(0, 1, 0)), 0, accuracy: 1e-3)
    }

    func testFollowPathSCurveDoesNotFlipAtInflection() {
        // Planar S-curve in XY plane (inflection in middle): normal (+Z) must never flip.
        let sCurve = SweepPathSegment(shape: .spline, points: [
            SIMD3(0, 0, 0), SIMD3(10, 20, 0), SIMD3(20, -20, 0), SIMD3(30, 0, 0),
        ])
        let transforms = PatternKit.pathTransforms(
            segments: [sCurve], count: 11, distanceType: .total, rotateInstances: true, referencePoint: .zero)
        XCTAssertEqual(transforms.count, 11)
        for t in transforms {
            let zAxis = t.rotation.act(SIMD3(0, 0, 1))
            XCTAssertEqual(zAxis.z, 1, accuracy: 1e-6, "Planar RMF must keep +Z upright through S-curve inflection")
        }
    }

    func testFollowPathMultiBodyRigidPivotAboutReferencePoint() {
        // 90° L-path: (0,0,0) -> (20,0,0) -> (20,20,0).
        let lPath = [
            SweepPathSegment(shape: .line, points: [SIMD3(0, 0, 0), SIMD3(20, 0, 0)]),
            SweepPathSegment(shape: .line, points: [SIMD3(20, 0, 0), SIMD3(20, 20, 0)]),
        ]
        // Reference point is at (5, 0, 0). Copy at end (s = 40) translates ref by (20, 20, 0) and rotates +90° about Z.
        let ref = SIMD3<Double>(5, 0, 0)
        let transforms = PatternKit.pathTransforms(
            segments: lPath, count: 2, distanceType: .total, rotateInstances: true, referencePoint: ref)
        let endT = transforms[1]
        let movedRef = endT.applying(to: ref)
        XCTAssertEqual(simd_distance(movedRef, ref + SIMD3(20, 20, 0)), 0, accuracy: 1e-6)
        // A second body offset by (+10, 0, 0) from ref rotates rigidly to (0, +10, 0) from movedRef.
        let secondBody = ref + SIMD3(10, 0, 0)
        let movedSecond = endT.applying(to: secondBody)
        XCTAssertEqual(simd_distance(movedSecond, movedRef + SIMD3(0, 10, 0)), 0, accuracy: 1e-6)
    }

    func testReverseDirectionFlipsTraversal() {
        let line = [SweepPathSegment(shape: .line, points: [SIMD3(0, 0, 0), SIMD3(40, 0, 0)])]
        let forward = PatternKit.pathTransforms(
            segments: line, reverseDirection: false, count: 3, distanceType: .total, rotateInstances: false)
        let reversed = PatternKit.pathTransforms(
            segments: line, reverseDirection: true, count: 3, distanceType: .total, rotateInstances: false)
        XCTAssertEqual(forward[1].translation.x, 20, accuracy: 1e-6)
        XCTAssertEqual(reversed[1].translation.x, -20, accuracy: 1e-6)
        XCTAssertEqual(reversed[2].translation.x, -40, accuracy: 1e-6)
    }

    // MARK: - Codable, Step Reopen & AgentExec

    func testPatternSpecAlongPathCodableRoundTrip() throws {
        let a = BodyID()
        var state = PathPatternState.opening(sources: [a], center: SIMD3(1, 2, 3))
        state.togglePathPiece(linePiece(SIMD3(0, 0, 0), SIMD3(30, 0, 0)))
        state.setDistanceType(.spacing)
        state.setSpacing(12)
        state.setCount(4)
        state.setRotateInstances(true)
        state.setReverseDirection(true)

        let spec = state.spec
        let data = try JSONEncoder().encode(spec)
        let decoded = try JSONDecoder().decode(PatternSpec.self, from: data)
        XCTAssertEqual(decoded, spec)
        XCTAssertEqual(decoded.kind, .alongPath)
        XCTAssertEqual(decoded.resolvedPathDistanceType, .spacing)
        XCTAssertTrue(decoded.isPathReversed)
        XCTAssertTrue(decoded.rotateInstances)
        XCTAssertEqual(decoded.path?.count, 1)

        // Reopen from recorded spec preserves values and path order.
        let reopened = PathPatternState.from(spec: decoded, sources: [a], center: SIMD3(1, 2, 3))
        XCTAssertEqual(reopened.resolvedPath, state.resolvedPath)
        XCTAssertEqual(reopened.spacing, 12, accuracy: 1e-9)
        XCTAssertEqual(reopened.count, 4)
        XCTAssertTrue(reopened.rotateInstances)
        XCTAssertTrue(reopened.reverseDirection)
    }

    func testAgentExecParsesAlongPathPolylineAndSegments() {
        let bodyID = UUID().uuidString
        let polyArgs: [String: Any] = [
            "bodyID": bodyID,
            "kind": "alongPath",
            "polyline": [[0.0, 0.0, 0.0], [20.0, 0.0, 0.0], [20.0, 20.0, 0.0]],
            "count": 5,
            "distanceType": "total",
            "rotateInstances": true,
            "reverseDirection": true,
        ]
        switch AgentExec.parse(["op": "feature.pattern", "args": polyArgs]) {
        case let .success(.pattern(_, spec, _, _, _)):
            XCTAssertEqual(spec.kind, .alongPath)
            XCTAssertEqual(spec.count, 5)
            XCTAssertEqual(spec.resolvedPathDistanceType, .total)
            XCTAssertTrue(spec.rotateInstances)
            XCTAssertTrue(spec.isPathReversed)
            XCTAssertEqual(spec.path?.count, 2)
        default:
            XCTFail("Expected successful alongPath parse")
        }

        // Missing path fails cleanly.
        let badArgs: [String: Any] = ["bodyID": bodyID, "kind": "alongPath", "count": 3]
        if case let .failure(err) = AgentExec.parse(["op": "feature.pattern", "args": badArgs]) {
            XCTAssertEqual(err.code, "missing_path")
        } else {
            XCTFail("Expected missing_path error")
        }
    }

    func testBooleanTargetsLifecycle() {
        let a = BodyID(), b = BodyID()
        var state = PathPatternState.opening(sources: [a], center: .zero)
        state.togglePathPiece(linePiece(.zero, SIMD3(50, 0, 0)))
        state.setDistanceType(.total)
        XCTAssertTrue(state.canApply)

        state.setOp(.subtract, touching: [])
        XCTAssertEqual(state.pickMode, .targets)
        XCTAssertEqual(state.status, .needsTargets(.subtract))
        XCTAssertFalse(state.canApply)

        state.tapBody(b)
        XCTAssertEqual(state.targets, [b])
        XCTAssertTrue(state.canApply)
        XCTAssertEqual(state.status, .ready(bodies: 1))

        state.setOp(.newBody, touching: [])
        XCTAssertEqual(state.pickMode, .path)
        XCTAssertEqual(state.status, .ready(bodies: 3))
    }

    func testStartPointTangentAndPlaneNormalStayInSketchPlaneAcrossAllPlanes() {
        let planes: [SketchPlane] = [
            .ground,
            SketchPlane(origin: SIMD3(0, 0, 5), xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0)),
            SketchPlane(origin: SIMD3(-3, 0, 0), xAxis: SIMD3(0, 0, -1), yAxis: SIMD3(0, 1, 0)),
            SketchPlane(
                origin: SIMD3(2, 4, -1),
                xAxis: simd_normalize(SIMD3(1, 1, 0)),
                yAxis: simd_normalize(SIMD3(-1, 1, 2))),
        ]
        let fitDesign = SplineDesign(
            type: .fit,
            points: [SIMD2(0, 0), SIMD2(15, 20), SIMD2(40, -10), SIMD2(65, 15)],
            closed: false)
        let controlDesign = SplineDesign(
            type: .control,
            points: [SIMD2(0, 0), SIMD2(10, 30), SIMD2(35, -20), SIMD2(60, 10)],
            closed: false)

        for plane in planes {
            let n = simd_normalize(plane.normal)
            let cases: [(SplineDesign, Bool)] = [
                (fitDesign, true),
                (fitDesign, false), // baked polyline fallback (`exact == nil`)
                (controlDesign, true),
                (controlDesign, false),
            ]
            for (design, useExact) in cases {
                let entityID = UUID()
                let baked = SplineConstruction.bake(design)
                let entity = SketchEntity.spline(id: entityID, points: baked, closed: false)
                let exact = useExact ? SplineConstruction.exactCurve(design) : nil
                guard let segs = PathPatternChain.segments(of: entity, exact: exact, side: 0, in: plane) else {
                    XCTFail("Expected usable spline segments")
                    continue
                }
                let piece = PathPatternPiece(
                    source: .sketchEntity(SketchID(), entity: entityID, side: 0),
                    label: "Spline",
                    segments: segs,
                    displayPolyline: PathPatternChain.displayPolyline(of: segs),
                    planeNormal: n)

                // Test both orientations via `orientOpen` (source near start vs near end)
                // and explicit `reverseDirection`.
                let nearStart = plane.toWorld(design.points[0]) + n * 5
                let nearEnd = plane.toWorld(design.points[design.points.count - 1]) + n * 5
                for center in [nearStart, nearEnd] {
                    var state = PathPatternState.opening(sources: [BodyID()], center: center)
                    state.togglePathPiece(piece)
                    for reversed in [false, true] {
                        state.setReverseDirection(reversed)
                        guard let start = state.pathStartPoint,
                              let tangent = state.initialTangent,
                              let planeNormal = state.pathPlaneNormal,
                              let path = PatternPath(segments: state.resolvedPath, reverseDirection: reversed) else {
                            XCTFail("Missing start frame")
                            continue
                        }
                        // Start point lies strictly on the sketch plane.
                        XCTAssertEqual(simd_dot(start - plane.origin, n), 0, accuracy: 1e-6)
                        // Start tangent lies strictly in the sketch plane.
                        XCTAssertEqual(simd_dot(tangent, n), 0, accuracy: 1e-6)
                        // Start tangent points strictly INTO the path from `start`.
                        let ahead = path.sample(at: min(0.5, path.totalLength * 0.05)).point
                        let chord = simd_normalize(ahead - start)
                        XCTAssertGreaterThan(simd_dot(chord, tangent), 0.95)
                        // Resolved plane normal matches the sketch plane's normal.
                        XCTAssertEqual(abs(simd_dot(planeNormal, n)), 1, accuracy: 1e-6)
                    }
                }
            }
        }
    }

    func testDegenerateLeadingSpanDoesNotFallbackToWorldXAxis() {
        // Spline strictly on the YZ plane (x = 0) with a degenerate zero-length first span.
        let p0 = SIMD3<Double>(0, 0, 0)
        let seg = SweepPathSegment(shape: .spline, points: [
            p0, p0, p0, p0,
            SIMD3(0, 10, 10), SIMD3(0, 20, 20), SIMD3(0, 30, 30),
        ])
        guard let path = PatternPath(segments: [seg]) else {
            return XCTFail("Expected valid path")
        }
        // Must stay in the YZ plane (x == 0), never falling back to (1, 0, 0).
        XCTAssertEqual(path.startTangent.x, 0, accuracy: 1e-6)
        XCTAssertGreaterThan(simd_dot(path.startTangent, simd_normalize(SIMD3(0, 1, 1))), 0.99)
    }

    func testPatternArrowSlabLiesInPathPlane() {
        let centre = SIMD3<Float>(10, 0, 0)
        let axis = SIMD3<Float>(0, 0, 1)
        let planeNormal = SIMD3<Float>(0, 1, 0) // XZ ground plane

        // Across oblique, near-edge-on, strictly edge-on, opposite-side, and
        // along-axis views, the arrow slab stays strictly locked to `planeNormal`.
        let eyes: [SIMD3<Float>] = [
            SIMD3(40, 35, 30),
            SIMD3(50, 3, 0),
            SIMD3(50, 0, 0),
            SIMD3(40, -35, 30),
            SIMD3(10, 0, 50),
        ]
        for eye in eyes {
            guard let slab = GizmoSlab.patternArrow(
                centre: centre, axis: axis, eye: eye, unit: 5, planeNormal: planeNormal) else {
                XCTFail("Expected arrow slab for eye \(eye)")
                continue
            }
            XCTAssertEqual(abs(simd_dot(slab.normal, planeNormal)), 1, accuracy: 1e-5,
                           "Slab must stay strictly on the path plane for eye \(eye)")
            for pt in slab.outline {
                XCTAssertEqual(simd_dot(pt - centre, planeNormal), 0, accuracy: 1e-4,
                               "Outline vertex must lie in the path plane for eye \(eye)")
            }
            XCTAssertFalse(slab.visibleFaces(eye: eye).isEmpty,
                           "3D slab must remain visible even edge-on for eye \(eye)")
        }
    }

    func testReproduceExactUserSketch2() throws {
        let sketch2JSON = """
        {
          "id": {"raw": "171F6EC0-92A1-4C90-963F-0F7BB6EDF47D"},
          "name": "Sketch 2",
          "plane": {"origin": [0, 0, 0], "xAxis": [1, 0, 0], "yAxis": [0, 1, 0]},
          "entities": [
            {
              "spline": {
                "id": "03D496F9-0159-4FBD-AA08-8B6DEFC5C4A7",
                "closed": false,
                "points": [
                  [7, 6],
                  [7.057029502190177, 6.00012704619655],
                  [7.903055923317306, 6.032099971064816],
                  [8.7865727925941, 6.126591435185183],
                  [9.65140013191911, 6.28076171875],
                  [10.498387465381047, 6.491898148148149],
                  [11.328384317068629, 6.757288049768519],
                  [12.142240211070575, 7.07421875],
                  [12.940804671475604, 7.439977575231482],
                  [13.72492722237243, 7.851851851851853],
                  [14.495457387849775, 8.30712890625],
                  [15.253244691996352, 8.803096064814813],
                  [15.999138658900886, 9.337040653935187],
                  [16.733988812652086, 9.90625],
                  [17.458644677338672, 10.508011429398147],
                  [18.17395577704937, 11.139612268518519],
                  [18.880771635872886, 11.79833984375],
                  [19.579941777897943, 12.481481481481481],
                  [20.27231572721326, 13.186324508101851],
                  [20.958743007907554, 13.91015625],
                  [21.64007314406954, 14.650264033564813],
                  [22.31715565978794, 15.403935185185187],
                  [22.990840079151464, 16.16845703125],
                  [23.661975926248836, 16.94111689814815],
                  [24.331412725168782, 17.71920211226852],
                  [24.95822210996508, 18.451171985378974],
                  [25, 18.5]
                ]
              }
            }
          ],
          "isHidden": false,
          "constructionEntityIDs": [],
          "constraints": [],
          "dimensions": [],
          "patternLinks": [],
          "rectangleSizingAnchors": [],
          "rotatedRectangleEdges": [],
          "disconnectedEndpoints": [],
          "circleRadiusDirections": [],
          "lineDimensionKinds": [],
          "splineDesigns": [
            "03D496F9-0159-4FBD-AA08-8B6DEFC5C4A7",
            {
              "type": "fit",
              "points": [[7, 6], [25, 18.5]],
              "closed": false,
              "tangents": {
                "0": {
                  "direction": [1, 0],
                  "inLength": 0,
                  "outLength": 7.304869000270376,
                  "drawn": true
                }
              }
            }
          ]
        }
        """
        let sketch = try JSONDecoder().decode(Sketch.self, from: Data(sketch2JSON.utf8))
        let entity = sketch.entities[0]
        let exact = sketch.exactSplineCurve(for: entity.id)
        let segs = try XCTUnwrap(PathPatternChain.segments(of: entity, exact: exact, side: 0, in: sketch.plane))
        let piece = PathPatternPiece(
            source: .sketchEntity(sketch.id, entity: entity.id, side: 0),
            label: "Spline",
            segments: segs,
            displayPolyline: PathPatternChain.displayPolyline(of: segs),
            planeNormal: simd_normalize(sketch.plane.normal))
        var state = PathPatternState.opening(sources: [BodyID()], center: SIMD3(0, 6.5, 0))
        state.togglePathPiece(piece)
        let start = try XCTUnwrap(state.pathStartPoint)
        let tangent = try XCTUnwrap(state.initialTangent)
        let normal = try XCTUnwrap(state.pathPlaneNormal)
        XCTAssertEqual(simd_distance(start, SIMD3(7, 6, 0)), 0, accuracy: 1e-6)
        XCTAssertEqual(simd_distance(tangent, SIMD3(1, 0, 0)), 0, accuracy: 1e-6)
        XCTAssertEqual(abs(simd_dot(normal, SIMD3(0, 0, 1))), 1, accuracy: 1e-6)
    }
}
