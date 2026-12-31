//
//  RotateAroundAxisBuild.swift
//  modlr3d
//
//  Pure geometry helpers for Rotate Around Axis: rigid body transform rotation,
//  angle normalization, rotated copy payloads, and planar face tilt.
//

import Euclid
import Foundation
import simd

nonisolated enum RotateAroundAxisBuild {
    /// Result of tilting a planar face about an axis.
    enum FaceTiltResult: Sendable {
        /// Analytic B-rep solid updated without mesh degradation.
        case exact(BRepHandle)
        /// Mesh-only fallback result; `warning` is `BooleanToolText.meshWarning`
        /// when an analytic solid fell back to mesh, or `nil` for a mesh body.
        case mesh(Euclid.Mesh, warning: String?)
        /// Operation refused (invalid angle, non-tilt axis, or slanted walls
        /// where exact draft failed).
        case failure(String)
    }

    /// Result of applying all Rotate Around Axis face and edge deformations on one body.
    enum BodyDeformResult: Sendable {
        /// Analytic B-rep solid updated without mesh degradation (carries `warning`
        /// only if an earlier step already downgraded, though exact handles carry `nil`).
        case exact(BRepHandle, warning: String?)
        /// Closed mesh fallback (carries `BooleanToolText.meshWarning` when degraded
        /// from an analytic B-rep, or `nil` for an already mesh-only body).
        case mesh(Euclid.Mesh, warning: String?)
        /// Operation refused cleanly; caller must leave the body unchanged.
        case failure(String)
    }

    /// Maximum tilt angle magnitude allowed before refusing.
    static let maxTiltAngleDegrees: Double = 89.0

    /// Maximum `|dot(axisDir, faceNormal)|` for an axis to qualify as a tilt.
    static let tiltPerpendicularDotTolerance: Double = 1e-4

    /// Maximum `|dot(wallNormal, faceNormal)|` for neighbouring walls to be
    /// considered perpendicular to the tilted face.
    private static let wallPerpendicularDotTolerance: Double = 1e-3

    private struct EdgeKey: Hashable {
        let a: SIMD3<Int64>
        let b: SIMD3<Int64>

        init(_ p: SIMD3<Float>, _ q: SIMD3<Float>) {
            let inv: Float = 100_000 // 1e-5 weld quantum
            let kp = SIMD3(
                MeshQuantize.key64(p.x, inverseQuantum: inv),
                MeshQuantize.key64(p.y, inverseQuantum: inv),
                MeshQuantize.key64(p.z, inverseQuantum: inv)
            )
            let kq = SIMD3(
                MeshQuantize.key64(q.x, inverseQuantum: inv),
                MeshQuantize.key64(q.y, inverseQuantum: inv),
                MeshQuantize.key64(q.z, inverseQuantum: inv)
            )
            if kp.x < kq.x || (kp.x == kq.x && (kp.y < kq.y || (kp.y == kq.y && kp.z <= kq.z))) {
                a = kp; b = kq
            } else {
                a = kq; b = kp
            }
        }
    }
    /// Result of rotating a body when Copy is enabled, preserving name,
    /// appearance, and exact solid/B-rep handles.
    struct BodyCopyPayload: Sendable {
        var sourceID: BodyID
        var name: String
        var transform: Transform3D
        var body: Body

        static func make(
            from source: Body,
            copyName: String,
            revision: UInt64,
            point: SIMD3<Double>,
            direction: SIMD3<Double>,
            angleDegrees: Double
        ) -> BodyCopyPayload {
            let rotated = RotateAroundAxisBuild.rotateTransform(
                source.transform,
                point: point,
                direction: direction,
                angleDegrees: angleDegrees
            )
            var clone = Body(
                id: BodyID(),
                name: copyName,
                transform: rotated,
                render: source.render,
                edges: source.edges,
                revision: revision
            )
            clone.primitive = source.primitive
            clone.euclid = source.euclid
            clone.brep = source.brep
            clone.material = source.material
            clone.faceMaterials = source.faceMaterials
            return BodyCopyPayload(
                sourceID: source.id,
                name: copyName,
                transform: rotated,
                body: clone
            )
        }
    }

    /// Rigidly rotates `transform` about the world axis `(point, direction)`
    /// by `angleDegrees` (right-handed).
    static func rotateTransform(
        _ transform: Transform3D,
        point: SIMD3<Double>,
        direction: SIMD3<Double>,
        angleDegrees: Double
    ) -> Transform3D {
        let len = simd_length(direction)
        guard len > 1e-12, angleDegrees.isFinite else { return transform }
        return transform.rotated(
            byRadians: angleDegrees * .pi / 180,
            aboutAxisThrough: point,
            direction: simd_normalize(direction)
        )
    }

    /// Clamps `degrees` to `[-360, 360]`, returning 0 for non-finite values.
    static func normalizedDegrees(_ degrees: Double) -> Double {
        guard degrees.isFinite else { return 0 }
        return max(-360.0, min(360.0, degrees))
    }

    /// Whether `degrees` represents no net rotation (0° or ±360°).
    static func isNoChangeAngle(_ degrees: Double) -> Bool {
        guard degrees.isFinite else { return true }
        return abs(degrees.remainder(dividingBy: 360.0)) < 1e-6
    }

    // MARK: - Planar Face Tilt (Spec §3.2)

    /// True when `axisDirection` is perpendicular to `faceNormal` within tolerance,
    /// meaning rotation about the axis tilts the face rather than twisting it.
    static func isTilt(axisDirection: SIMD3<Double>, faceNormal: SIMD3<Double>) -> Bool {
        let aLen = simd_length(axisDirection)
        let fLen = simd_length(faceNormal)
        guard aLen > 1e-12, fLen > 1e-12 else { return false }
        let a = axisDirection / aLen
        let f = faceNormal / fLen
        return abs(simd_dot(a, f)) < tiltPerpendicularDotTolerance
    }

    /// Computes the neutral plane `(origin, normal)` where the tilted face plane
    /// intersects the original face plane for a right-handed rotation of
    /// `angleDegrees` about `(axisPoint, axisDirection)`.
    ///
    /// Both `axisPoint`/`axisDirection` and `faceOrigin`/`faceNormal` must be in
    /// the same coordinate space.
    static func tiltHinge(
        axisPoint: SIMD3<Double>,
        axisDirection: SIMD3<Double>,
        faceOrigin: SIMD3<Double>,
        faceNormal: SIMD3<Double>,
        angleDegrees: Double
    ) -> (origin: SIMD3<Double>, normal: SIMD3<Double>) {
        let a = simd_length(axisDirection) > 1e-12
            ? simd_normalize(axisDirection)
            : SIMD3<Double>(0, 1, 0)
        let f = simd_length(faceNormal) > 1e-12
            ? simd_normalize(faceNormal)
            : SIMD3<Double>(0, 0, 1)
        let cross = simd_cross(a, f)
        let t = simd_length(cross) > 1e-12 ? simd_normalize(cross) : anyPerpendicular(to: f)
        let d = simd_dot(faceOrigin - axisPoint, f)
        let halfRadians = (angleDegrees * .pi / 180.0) * 0.5
        let hinge = axisPoint + d * f + (d * tan(halfRadians)) * t
        return (origin: hinge, normal: t)
    }

    /// True when every wall triangle neighbouring `face` in `render` is
    /// perpendicular to `face.normal`.
    ///
    /// Mesh fallback (`KernelOps.draftFace`) slides vertices along `face.normal`
    /// and is only geometrically valid when all neighbouring walls are
    /// perpendicular to the face.
    static func allNeighbourWallsPerpendicular(
        to face: PlanarFace,
        in render: RenderMesh,
        brep: BRepHandle?
    ) -> Bool {
        let triCount = render.triangleCount
        guard !face.triangles.isEmpty, triCount > 0 else { return false }
        let rawFaceNormal = SIMD3<Double>(
            Double(face.normal.x),
            Double(face.normal.y),
            Double(face.normal.z)
        )
        let faceNormalLen = simd_length(rawFaceNormal)
        guard faceNormalLen > 1e-12 else { return false }
        let faceNormal = rawFaceNormal / faceNormalLen

        let faceSet = Set(face.triangles)
        var faceEdges = Set<EdgeKey>()
        faceEdges.reserveCapacity(face.triangles.count * 3)
        for t in face.triangles where t >= 0 && t < triCount {
            let a = render.positions[Int(render.indices[t * 3])]
            let b = render.positions[Int(render.indices[t * 3 + 1])]
            let c = render.positions[Int(render.indices[t * 3 + 2])]
            faceEdges.insert(EdgeKey(a, b))
            faceEdges.insert(EdgeKey(b, c))
            faceEdges.insert(EdgeKey(c, a))
        }
        guard !faceEdges.isEmpty else { return false }

        let hasVertexNormals = brep != nil && render.normals.count == render.positions.count
        var checkedAnyNeighbour = false

        for t in 0..<triCount where !faceSet.contains(t) {
            let ia = Int(render.indices[t * 3])
            let ib = Int(render.indices[t * 3 + 1])
            let ic = Int(render.indices[t * 3 + 2])
            let pa = render.positions[ia]
            let pb = render.positions[ib]
            let pc = render.positions[ic]
            let sharesEdge = faceEdges.contains(EdgeKey(pa, pb))
                || faceEdges.contains(EdgeKey(pb, pc))
                || faceEdges.contains(EdgeKey(pc, pa))
            guard sharesEdge else { continue }

            if hasVertexNormals {
                let na = SIMD3<Double>(render.normals[ia])
                let nb = SIMD3<Double>(render.normals[ib])
                let nc = SIMD3<Double>(render.normals[ic])
                if simd_length(na) > 1e-6, simd_length(nb) > 1e-6, simd_length(nc) > 1e-6 {
                    checkedAnyNeighbour = true
                    for n in [na, nb, nc] {
                        let unit = simd_normalize(n)
                        if abs(simd_dot(unit, faceNormal)) >= wallPerpendicularDotTolerance {
                            return false
                        }
                    }
                    continue
                }
            }

            let ab = SIMD3<Double>(pb) - SIMD3<Double>(pa)
            let ac = SIMD3<Double>(pc) - SIMD3<Double>(pa)
            let cross = simd_cross(ab, ac)
            let len = simd_length(cross)
            guard len > 1e-12 else { continue }
            checkedAnyNeighbour = true
            let triNormal = cross / len
            if abs(simd_dot(triNormal, faceNormal)) >= wallPerpendicularDotTolerance {
                return false
            }
        }

        return checkedAnyNeighbour
    }

    /// Tilts a planar `face` of `body` about the world axis `(axisPoint, axisDirection)`
    /// by `angleDegrees` (right-handed).
    static func tiltFace(
        body: Body,
        face: PlanarFace,
        axisPoint: SIMD3<Double>,
        axisDirection: SIMD3<Double>,
        angleDegrees: Double
    ) -> FaceTiltResult {
        guard angleDegrees.isFinite else {
            return .failure(L("Invalid rotation angle."))
        }
        if abs(angleDegrees) < 1e-6 {
            if let brep = body.brep { return .exact(brep) }
            return .mesh(body.euclidMesh(), warning: nil)
        }
        guard abs(angleDegrees) < maxTiltAngleDegrees else {
            return .failure(L("That angle would turn the face past its walls. Use a smaller angle."))
        }
        guard let (localPoint, localDirection) = localAxis(
            point: axisPoint,
            direction: axisDirection,
            for: body.transform
        ) else {
            return .failure(L("Invalid rotation axis."))
        }

        let rawNormal = SIMD3<Double>(
            Double(face.normal.x),
            Double(face.normal.y),
            Double(face.normal.z)
        )
        guard simd_length(rawNormal) > 1e-12 else {
            return .failure(L("Invalid face normal."))
        }
        let faceNormal = simd_normalize(rawNormal)
        guard isTilt(axisDirection: localDirection, faceNormal: faceNormal) else {
            return .failure(L("The selected axis does not tilt this face."))
        }

        let (hinge, neutralNormal) = tiltHinge(
            axisPoint: localPoint,
            axisDirection: localDirection,
            faceOrigin: face.origin,
            faceNormal: faceNormal,
            angleDegrees: angleDegrees
        )
        let wallsPerpendicular = allNeighbourWallsPerpendicular(
            to: face,
            in: body.render,
            brep: body.brep
        )

        if let brep = body.brep {
            let pointOnFace = OCCTKernel.interiorPoint(of: face.triangles, in: body.render) ?? face.origin
            let tolerance = OCCTKernel.matchTolerance(for: brep)
            switch OCCTKernel.draftResult(
                brep,
                facesAt: [pointOnFace],
                degrees: angleDegrees,
                neutralOrigin: hinge,
                neutralNormal: neutralNormal,
                tolerance: tolerance
            ) {
            case .success(let drafted):
                return .exact(drafted)

            case .failure(let draftError):
                if wallsPerpendicular,
                   isTiltingDown(
                       face: face,
                       in: body.render,
                       hinge: hinge,
                       faceNormal: faceNormal,
                       neutralNormal: neutralNormal,
                       angleDegrees: angleDegrees
                   ),
                   let cutHandle = booleanCutTilt(
                       brep: brep,
                       face: face,
                       pointOnFace: pointOnFace,
                       tolerance: tolerance,
                       hinge: hinge,
                       axisDirection: localDirection,
                       faceNormal: faceNormal,
                       neutralNormal: neutralNormal,
                       angleDegrees: angleDegrees
                   ) {
                    return .exact(cutHandle)
                }

                if wallsPerpendicular {
                    let draftedMesh = KernelOps.draftFace(
                        mesh: body.euclidMesh(),
                        face: face,
                        neutralOrigin: hinge,
                        neutralNormal: neutralNormal,
                        degrees: angleDegrees
                    )
                    if !draftedMesh.polygons.isEmpty {
                        return .mesh(draftedMesh, warning: BooleanToolText.meshWarning)
                    }
                }
                return .failure(draftError.message)
            }
        }

        guard wallsPerpendicular else {
            return .failure(L("Cannot tilt a face whose neighbouring walls are not perpendicular."))
        }
        let draftedMesh = KernelOps.draftFace(
            mesh: body.euclidMesh(),
            face: face,
            neutralOrigin: hinge,
            neutralNormal: neutralNormal,
            degrees: angleDegrees
        )
        guard !draftedMesh.polygons.isEmpty else {
            return .failure(L("Could not tilt the face."))
        }
        return .mesh(draftedMesh, warning: nil)
    }

    static let selfIntersectionMessage = L("The shape would pass through itself at this angle.")

    /// Rotates a planar `face` of `body` about the world axis `(axisPoint, axisDirection)`
    /// by `angleDegrees` (right-handed). Uses exact draft tilt when the axis is
    /// parallel to the face plane, and rigid face rotation with exact ruled walls
    /// otherwise.
    static func rotateFace(
        body: Body,
        face: PlanarFace,
        axisPoint: SIMD3<Double>,
        axisDirection: SIMD3<Double>,
        angleDegrees: Double
    ) -> FaceTiltResult {
        guard angleDegrees.isFinite else {
            return .failure(L("Invalid rotation angle."))
        }
        if isNoChangeAngle(angleDegrees) {
            if let brep = body.brep { return .exact(brep) }
            return .mesh(body.euclidMesh(), warning: nil)
        }
        guard let (localPoint, localDirection) = localAxis(
            point: axisPoint,
            direction: axisDirection,
            for: body.transform
        ) else {
            return .failure(L("Invalid rotation axis."))
        }
        let rawNormal = SIMD3<Double>(
            Double(face.normal.x),
            Double(face.normal.y),
            Double(face.normal.z)
        )
        guard simd_length(rawNormal) > 1e-12 else {
            return .failure(L("Invalid face normal."))
        }
        let faceNormal = simd_normalize(rawNormal)
        if isTilt(axisDirection: localDirection, faceNormal: faceNormal) {
            return tiltFace(
                body: body,
                face: face,
                axisPoint: axisPoint,
                axisDirection: axisDirection,
                angleDegrees: angleDegrees
            )
        }

        let radians = angleDegrees * .pi / 180.0
        if let brep = body.brep {
            switch OCCTKernel.faceDeformResult(
                brep,
                face: face,
                deform: .rotate(angle: radians, axis: localDirection),
                pivot: localPoint
            ) {
            case .success(let deformed):
                return .exact(deformed)
            case .failure(let error):
                let message = error.message
                if message.contains("pass through itself") {
                    return .failure(selfIntersectionMessage)
                }
                return .failure(message)
            }
        }

        let rotatedMesh = KernelOps.rotateFace(
            mesh: body.euclidMesh(),
            face: face,
            angle: radians,
            axis: localDirection,
            pivot: localPoint
        )
        guard !rotatedMesh.polygons.isEmpty else {
            return .failure(L("Could not rotate the face."))
        }
        return .mesh(rotatedMesh, warning: nil)
    }

    // MARK: - Edges & Multi-Item Composition (Spec §3.4)

    /// Rotates a single edge (`edgePoints` in body-local space) about the world
    /// axis `(axisPoint, axisDirection)` by `angleDegrees` (right-handed).
    static func rotateEdge(
        body: Body,
        edgePoints: [SIMD3<Double>],
        axisPoint: SIMD3<Double>,
        axisDirection: SIMD3<Double>,
        angleDegrees: Double
    ) -> FaceTiltResult {
        guard angleDegrees.isFinite else {
            return .failure(L("Invalid rotation angle."))
        }
        if isNoChangeAngle(angleDegrees) {
            if let brep = body.brep { return .exact(brep) }
            return .mesh(body.euclidMesh(), warning: nil)
        }
        guard !edgePoints.isEmpty else {
            return .failure(L("No edge selected."))
        }
        guard let (localPoint, localDirection) = localAxis(
            point: axisPoint,
            direction: axisDirection,
            for: body.transform
        ) else {
            return .failure(L("Invalid rotation axis."))
        }
        if OCCTKernel.isEdgeOnAxis(
            points: edgePoints,
            axisPoint: localPoint,
            axisDirection: localDirection
        ) {
            return .failure(L("This edge lies on the axis and would not move."))
        }

        let radians = angleDegrees * .pi / 180.0
        if let brep = body.brep {
            let indices = OCCTKernel.vertexIndices(ofEdge: edgePoints, in: brep)
            guard !indices.isEmpty else {
                return .failure(L("Could not locate the edge on this solid."))
            }
            switch OCCTKernel.rotateVerticesResult(
                brep,
                vertexIndices: indices,
                angleRadians: radians,
                axisPoint: localPoint,
                axisDirection: localDirection
            ) {
            case .success(let deformed):
                return .exact(deformed)
            case .failure(let error):
                let message = error.message
                if case .invalidResult = error {
                    return .failure(message.contains("pass through itself") || message.contains("turned inside out") || message.contains("failed validity checking")
                        ? selfIntersectionMessage : message)
                }
                if message.contains("pass through itself")
                    || message.contains("turned inside out")
                    || message.contains("failed validity checking") {
                    return .failure(selfIntersectionMessage)
                }
                if message.contains("shrink to nothing") {
                    return .failure(message)
                }
                if let fallback = meshRotateVertices(
                    mesh: body.euclidMesh(),
                    faces: [],
                    edgePointGroups: [edgePoints],
                    edgeSegments: segmentsFromPoints(edgePoints),
                    angleRadians: radians,
                    axisPoint: localPoint,
                    axisDirection: localDirection
                ) {
                    return .mesh(fallback, warning: BooleanToolText.meshWarning)
                }
                return .failure(message)
            }
        }

        guard let rotatedMesh = meshRotateVertices(
            mesh: body.euclidMesh(),
            faces: [],
            edgePointGroups: [edgePoints],
            edgeSegments: segmentsFromPoints(edgePoints),
            angleRadians: radians,
            axisPoint: localPoint,
            axisDirection: localDirection
        ) else {
            return .failure(L("Could not rotate the edge."))
        }
        return .mesh(rotatedMesh, warning: nil)
    }

    /// Applies all picked faces and edges on `body` about the world axis
    /// `(axisPoint, axisDirection)` by `angleDegrees`. Tilts run sequentially
    /// first, then remaining rigid face vertices and edge vertices combine into
    /// a single B-rep vertex transform (falling back to a closed mesh only on
    /// non-self-intersection failures).
    static func applyToBody(
        body: Body,
        faces: [MixedPick.FaceItem],
        edges: [MixedPick.EdgeItem],
        axisPoint: SIMD3<Double>,
        axisDirection: SIMD3<Double>,
        angleDegrees: Double
    ) -> BodyDeformResult {
        guard angleDegrees.isFinite else {
            return .failure(L("Invalid rotation angle."))
        }
        if (faces.isEmpty && edges.isEmpty) || isNoChangeAngle(angleDegrees) {
            if let brep = body.brep { return .exact(brep, warning: nil) }
            return .mesh(body.euclidMesh(), warning: nil)
        }
        guard let (localPoint, localDirection) = localAxis(
            point: axisPoint,
            direction: axisDirection,
            for: body.transform
        ) else {
            return .failure(L("Invalid rotation axis."))
        }

        struct FaceDescriptor {
            var face: PlanarFace
            var centroid: SIMD3<Double>
            var normal: SIMD3<Double>
            var isTilt: Bool
        }

        var descriptors: [FaceDescriptor] = []
        descriptors.reserveCapacity(faces.count)
        for item in faces {
            guard let seed = item.triangles.first(where: { $0 >= 0 && $0 < body.render.triangleCount }),
                  let planar = FaceTopology.planarFace(in: body.render, seedTriangle: seed) else {
                return .failure(L("Could not locate the selected face."))
            }
            let rawNormal = SIMD3<Double>(planar.normal)
            guard simd_length(rawNormal) > 1e-12 else {
                return .failure(L("Invalid face normal."))
            }
            let unitNormal = simd_normalize(rawNormal)
            descriptors.append(FaceDescriptor(
                face: planar,
                centroid: KernelOps.faceCentroidPoint(planar),
                normal: unitNormal,
                isTilt: isTilt(axisDirection: localDirection, faceNormal: unitNormal)
            ))
        }

        let tiltDescriptors = descriptors.filter(\.isTilt)
        let rigidDescriptors = descriptors.filter { !$0.isTilt }

        var workingBody = body
        var warning: String?
        let hadInputBrep = body.brep != nil

        for (index, descriptor) in tiltDescriptors.enumerated() {
            let currentFace: PlanarFace
            if index == 0 {
                currentFace = descriptor.face
            } else if let refound = findPlanarFace(
                in: workingBody.render,
                nearCentroid: descriptor.centroid,
                normal: descriptor.normal
            ) {
                currentFace = refound
            } else {
                return .failure(L("Could not locate the next face after tilting."))
            }

            switch tiltFace(
                body: workingBody,
                face: currentFace,
                axisPoint: axisPoint,
                axisDirection: axisDirection,
                angleDegrees: angleDegrees
            ) {
            case .exact(let updatedBrep):
                workingBody.primitive = nil
                guard workingBody.adoptBRep(updatedBrep) else {
                    return .failure(L("Could not update the tilted solid."))
                }
            case .mesh(let updatedMesh, let tiltWarning):
                if let tiltWarning { warning = tiltWarning }
                workingBody = Body(
                    id: workingBody.id,
                    name: workingBody.name,
                    transform: workingBody.transform,
                    primitive: nil,
                    euclidMesh: updatedMesh,
                    revision: workingBody.meshRevision
                )
            case .failure(let message):
                return .failure(message)
            }
        }

        if rigidDescriptors.isEmpty && edges.isEmpty {
            if let brep = workingBody.brep {
                return .exact(brep, warning: warning)
            }
            let mesh = workingBody.euclidMesh()
            guard isValidClosedMesh(mesh) else {
                return .failure(L("Could not build a closed solid."))
            }
            return .mesh(mesh, warning: warning)
        }

        var rigidFaces: [PlanarFace] = []
        rigidFaces.reserveCapacity(rigidDescriptors.count)
        for descriptor in rigidDescriptors {
            if tiltDescriptors.isEmpty {
                rigidFaces.append(descriptor.face)
            } else if let refound = findPlanarFace(
                in: workingBody.render,
                nearCentroid: descriptor.centroid,
                normal: descriptor.normal
            ) {
                rigidFaces.append(refound)
            } else {
                return .failure(L("Could not locate the selected face."))
            }
        }

        var hasOnAxisEdge = false
        var movingEdges: [MixedPick.EdgeItem] = []
        for edge in edges {
            let pts = points(of: edge)
            guard !pts.isEmpty else { continue }
            if OCCTKernel.isEdgeOnAxis(
                points: pts,
                axisPoint: localPoint,
                axisDirection: localDirection
            ) {
                hasOnAxisEdge = true
            } else {
                movingEdges.append(edge)
            }
        }

        if hasOnAxisEdge && rigidFaces.isEmpty && movingEdges.isEmpty {
            return .failure(L("This edge lies on the axis and would not move."))
        }

        let radians = angleDegrees * .pi / 180.0
        let edgePointGroups = movingEdges.map(points(of:))
        let edgeSegments = movingEdges.flatMap(\.edges)

        if let brep = workingBody.brep {
            var vertexSet = Set<Int>()
            for face in rigidFaces {
                vertexSet.formUnion(OCCTKernel.vertexIndices(onFace: face, in: brep))
            }
            for pts in edgePointGroups {
                vertexSet.formUnion(OCCTKernel.vertexIndices(ofEdge: pts, in: brep))
            }
            guard !vertexSet.isEmpty else {
                return .failure(L("Could not locate the selected geometry on this solid."))
            }

            switch OCCTKernel.rotateVerticesResult(
                brep,
                vertexIndices: Array(vertexSet).sorted(),
                angleRadians: radians,
                axisPoint: localPoint,
                axisDirection: localDirection
            ) {
            case .success(let deformed):
                return .exact(deformed, warning: warning)
            case .failure(let error):
                let message = error.message
                if case .invalidResult = error {
                    return .failure(message.contains("pass through itself") || message.contains("turned inside out") || message.contains("failed validity checking")
                        ? selfIntersectionMessage : message)
                }
                if message.contains("pass through itself")
                    || message.contains("turned inside out")
                    || message.contains("failed validity checking") {
                    return .failure(selfIntersectionMessage)
                }
                if message.contains("shrink to nothing") {
                    return .failure(message)
                }
                if let fallback = meshRotateVertices(
                    mesh: workingBody.euclidMesh(),
                    faces: rigidFaces,
                    edgePointGroups: edgePointGroups,
                    edgeSegments: edgeSegments,
                    angleRadians: radians,
                    axisPoint: localPoint,
                    axisDirection: localDirection
                ) {
                    return .mesh(fallback, warning: BooleanToolText.meshWarning)
                }
                return .failure(message)
            }
        }

        guard let meshResult = meshRotateVertices(
            mesh: workingBody.euclidMesh(),
            faces: rigidFaces,
            edgePointGroups: edgePointGroups,
            edgeSegments: edgeSegments,
            angleRadians: radians,
            axisPoint: localPoint,
            axisDirection: localDirection
        ) else {
            return .failure(L("Could not rotate the selected geometry."))
        }
        return .mesh(meshResult, warning: warning ?? (hadInputBrep ? BooleanToolText.meshWarning : nil))
    }

    /// Drops edges and faces whose `bodyID` is covered by a picked whole body.
    static func filterRedundantItems(
        _ items: [RotateAroundAxisState.Item]
    ) -> (
        bodies: [BodyID],
        facesByBody: [BodyID: [MixedPick.FaceItem]],
        edgesByBody: [BodyID: [MixedPick.EdgeItem]]
    ) {
        var bodies: [BodyID] = []
        var bodySet = Set<BodyID>()
        for item in items {
            if case .body(let id) = item.target, bodySet.insert(id).inserted {
                bodies.append(id)
            }
        }

        var facesByBody: [BodyID: [MixedPick.FaceItem]] = [:]
        var edgesByBody: [BodyID: [MixedPick.EdgeItem]] = [:]
        for item in items {
            switch item.target {
            case .body:
                break
            case .face(let face) where !bodySet.contains(face.bodyID):
                facesByBody[face.bodyID, default: []].append(face)
            case .edge(let edge) where !bodySet.contains(edge.bodyID):
                edgesByBody[edge.bodyID, default: []].append(edge)
            default:
                break
            }
        }
        return (bodies, facesByBody, edgesByBody)
    }

    /// Drops whole-body-owned faces/edges as well as edges whose endpoints all
    /// lie on a picked planar face of the same body.
    static func filterRedundantItems(
        _ items: [RotateAroundAxisState.Item],
        in bodiesByID: [BodyID: Body]
    ) -> (
        bodies: [BodyID],
        facesByBody: [BodyID: [MixedPick.FaceItem]],
        edgesByBody: [BodyID: [MixedPick.EdgeItem]]
    ) {
        var filtered = filterRedundantItems(items)
        for (bodyID, edges) in filtered.edgesByBody {
            guard let body = bodiesByID[bodyID],
                  let faceItems = filtered.facesByBody[bodyID],
                  !faceItems.isEmpty else {
                continue
            }
            let facePredicates: [(SIMD3<Double>) -> Bool] = faceItems.compactMap { faceItem in
                guard let seed = faceItem.triangles.first(where: { $0 >= 0 && $0 < body.render.triangleCount }),
                      let planar = FaceTopology.planarFace(in: body.render, seedTriangle: seed) else {
                    return nil
                }
                return KernelOps.faceContains(planar)
            }
            guard !facePredicates.isEmpty else { continue }
            let kept = edges.filter { edge in
                let pts = points(of: edge)
                guard !pts.isEmpty else { return true }
                return !facePredicates.contains { onFace in pts.allSatisfy(onFace) }
            }
            if kept.isEmpty {
                filtered.edgesByBody.removeValue(forKey: bodyID)
            } else {
                filtered.edgesByBody[bodyID] = kept
            }
        }
        return filtered
    }

    // MARK: - Private Composition & Mesh Helpers

    private static func points(of edgeItem: MixedPick.EdgeItem) -> [SIMD3<Double>] {
        edgeItem.edges.flatMap { [SIMD3<Double>($0.start), SIMD3<Double>($0.end)] }
    }

    private static func segmentsFromPoints(_ points: [SIMD3<Double>]) -> [SelectableEdge] {
        guard points.count >= 2 else { return [] }
        return zip(points, points.dropFirst()).map { a, b in
            SelectableEdge(
                start: SIMD3<Float>(a),
                end: SIMD3<Float>(b),
                normalA: SIMD3<Float>(0, 0, 1),
                normalB: SIMD3<Float>(0, 0, 1),
                isConvex: true
            )
        }
    }

    private static func findPlanarFace(
        in render: RenderMesh,
        nearCentroid targetCentroid: SIMD3<Double>,
        normal targetNormal: SIMD3<Double>
    ) -> PlanarFace? {
        let candidates = FaceTopology.enumerateFaces(in: render).planar
        var best: (face: PlanarFace, distSq: Double)?
        for candidate in candidates {
            let n = SIMD3<Double>(candidate.normal)
            let len = simd_length(n)
            guard len > 1e-12, simd_dot(n / len, targetNormal) > 0.9 else { continue }
            let d = simd_length_squared(KernelOps.faceCentroidPoint(candidate) - targetCentroid)
            if best == nil || d < best!.distSq {
                best = (candidate, d)
            }
        }
        return best?.face
    }

    private static func meshRotateVertices(
        mesh: Euclid.Mesh,
        faces: [PlanarFace],
        edgePointGroups: [[SIMD3<Double>]],
        edgeSegments: [SelectableEdge],
        angleRadians: Double,
        axisPoint: SIMD3<Double>,
        axisDirection: SIMD3<Double>
    ) -> Euclid.Mesh? {
        let axisLen = simd_length(axisDirection)
        guard angleRadians.isFinite, abs(angleRadians) > 1e-9, axisLen > 1e-12 else {
            return nil
        }
        let unitAxis = axisDirection / axisLen
        let facePredicates = faces.map { KernelOps.faceContains($0) }
        let edgePoints = edgePointGroups.flatMap { $0 }
        let tolSq: Double = 1e-6 // (1e-3 mm)^2

        func isMoving(_ pos: Vector) -> Bool {
            let p = SIMD3<Double>(pos.x, pos.y, pos.z)
            if facePredicates.contains(where: { $0(p) }) {
                return true
            }
            if edgePoints.contains(where: { simd_length_squared(p - $0) <= tolSq }) {
                return true
            }
            for seg in edgeSegments {
                let a = SIMD3<Double>(seg.start)
                let b = SIMD3<Double>(seg.end)
                if pointSegmentDistanceSquared(p, a, b) <= tolSq {
                    return true
                }
            }
            return false
        }

        let isTwist = faces.contains { face in
            let n = SIMD3<Double>(face.normal)
            let len = simd_length(n)
            return len > 1e-12 && abs(simd_dot(unitAxis, n / len)) > 0.98
        }
        let degrees = abs(angleRadians) * 180.0 / .pi
        var initialN = (isTwist || !edgePoints.isEmpty || !edgeSegments.isEmpty)
            ? min(max(Int((degrees / 8.0).rounded(.up)), 3), 8)
            : 1
        let budget = 40_000
        while initialN > 1, mesh.polygons.count * initialN * initialN > budget {
            initialN -= 1
        }

        let av = Vector(unitAxis.x, unitAxis.y, unitAxis.z)
        let center = Vector(axisPoint.x, axisPoint.y, axisPoint.z)
        func rotate(_ v: Vector, by ang: Double) -> Vector {
            let c = cos(ang), s = sin(ang)
            return v * c + av.cross(v) * s + av * (v.dot(av) * (1 - c))
        }

        let triangles = EuclidBridge.triangles(of: mesh)
        func buildMesh(subdivision n: Int) -> Euclid.Mesh? {
            var polygons: [Euclid.Polygon] = []
            polygons.reserveCapacity(triangles.count)
            for polygon in triangles {
                let verts = polygon.vertices
                guard verts.count == 3, verts.contains(where: { isMoving($0.position) }) else {
                    polygons.append(polygon)
                    continue
                }
                let p = verts.map(\.position)
                let f = verts.map { isMoving($0.position) ? 1.0 : 0.0 }
                func emit(_ x: Vector, _ y: Vector, _ z: Vector) {
                    let nrm = KernelOps.newellNormal([x, y, z])
                    if let tri = Euclid.Polygon([
                        Euclid.Vertex(x, nrm),
                        Euclid.Vertex(y, nrm),
                        Euclid.Vertex(z, nrm),
                    ]) {
                        polygons.append(tri)
                    }
                }
                if n <= 1 {
                    let moved = (0..<3).map { k in
                        f[k] > 0.5 ? center + rotate(p[k] - center, by: angleRadians) : p[k]
                    }
                    emit(moved[0], moved[1], moved[2])
                    continue
                }
                func point(_ i: Int, _ j: Int) -> Vector {
                    let w1 = Double(i) / Double(n), w2 = Double(j) / Double(n)
                    let w0 = 1.0 - w1 - w2
                    let pos = p[0] * w0 + p[1] * w1 + p[2] * w2
                    let t = f[0] * w0 + f[1] * w1 + f[2] * w2
                    return t > 1e-9 ? center + rotate(pos - center, by: angleRadians * t) : pos
                }
                var grid: [[Vector]] = []
                for i in 0...n {
                    grid.append((0...(n - i)).map { point(i, $0) })
                }
                for i in 0..<n {
                    for j in 0..<(n - i) {
                        emit(grid[i][j], grid[i + 1][j], grid[i][j + 1])
                        if i + j < n - 1 {
                            emit(grid[i + 1][j], grid[i + 1][j + 1], grid[i][j + 1])
                        }
                    }
                }
            }
            guard !polygons.isEmpty else { return nil }
            let built = Euclid.Mesh(polygons).makeWatertight()
                .smoothingNormals(forAnglesGreaterThan: .degrees(44))
            return isValidClosedMesh(built) ? built : nil
        }

        if let built = buildMesh(subdivision: initialN) {
            return built
        }
        if initialN > 1 {
            return buildMesh(subdivision: 1)
        }
        return nil
    }

    private static func pointSegmentDistanceSquared(
        _ p: SIMD3<Double>,
        _ a: SIMD3<Double>,
        _ b: SIMD3<Double>
    ) -> Double {
        let ab = b - a
        let lenSq = simd_length_squared(ab)
        guard lenSq > 1e-18 else { return simd_length_squared(p - a) }
        let t = max(0.0, min(1.0, simd_dot(p - a, ab) / lenSq))
        let closest = a + ab * t
        return simd_length_squared(p - closest)
    }

    private static func isValidClosedMesh(_ mesh: Euclid.Mesh) -> Bool {
        guard !mesh.polygons.isEmpty else { return false }
        let render = EuclidBridge.renderMesh(from: mesh)
        guard !render.positions.isEmpty, MeshIntegrity.isClosed(render) else { return false }
        return signedVolume(of: render) > 1e-6
    }

    private static func signedVolume(of render: RenderMesh) -> Double {
        var total = 0.0
        for t in 0..<render.triangleCount {
            let a = SIMD3<Double>(render.positions[Int(render.indices[3 * t])])
            let b = SIMD3<Double>(render.positions[Int(render.indices[3 * t + 1])])
            let c = SIMD3<Double>(render.positions[Int(render.indices[3 * t + 2])])
            total += simd_dot(a, simd_cross(b, c))
        }
        return total / 6.0
    }

    // MARK: - Private Tilt Helpers

    /// Converts a world-space axis `(point, direction)` into body-local space.
    private static func localAxis(
        point: SIMD3<Double>,
        direction: SIMD3<Double>,
        for transform: Transform3D
    ) -> (point: SIMD3<Double>, direction: SIMD3<Double>)? {
        let dirLen = simd_length(direction)
        guard dirLen > 1e-12, abs(transform.scale) > 1e-12 else { return nil }
        let invRot = transform.rotation.inverse
        let localPoint = invRot.act(point - transform.translation) / transform.scale
        let localDirection = simd_normalize(invRot.act(direction / dirLen))
        return (localPoint, localDirection)
    }

    /// True when every vertex of `face` lies on or above the rotated face plane
    /// (i.e. the tilt only cuts inward into the body and never pulls outward).
    private static func isTiltingDown(
        face: PlanarFace,
        in render: RenderMesh,
        hinge: SIMD3<Double>,
        faceNormal: SIMD3<Double>,
        neutralNormal: SIMD3<Double>,
        angleDegrees: Double
    ) -> Bool {
        let rad = angleDegrees * .pi / 180.0
        let tiltedNormal = simd_normalize(cos(rad) * faceNormal + sin(rad) * neutralNormal)
        var minSigned = Double.infinity
        var maxSigned = -Double.infinity
        let triCount = render.triangleCount

        for t in face.triangles where t >= 0 && t < triCount {
            for k in 0..<3 {
                let idx = Int(render.indices[t * 3 + k])
                let p = SIMD3<Double>(render.positions[idx])
                let signed = simd_dot(p - hinge, tiltedNormal)
                minSigned = min(minSigned, signed)
                maxSigned = max(maxSigned, signed)
            }
        }
        return minSigned >= -1e-4 && maxSigned > 1e-4
    }

    /// Exact boolean cut fallback for large downward tilts on perpendicular-walled
    /// faces where `BRepOffsetAPI_DraftAngle` fails because a far wall vanishes.
    private static func booleanCutTilt(
        brep: BRepHandle,
        face: PlanarFace,
        pointOnFace: SIMD3<Double>,
        tolerance: Double,
        hinge: SIMD3<Double>,
        axisDirection: SIMD3<Double>,
        faceNormal: SIMD3<Double>,
        neutralNormal: SIMD3<Double>,
        angleDegrees: Double
    ) -> BRepHandle? {
        guard let bounds = OCCTKernel.bounds(brep) else { return nil }
        let diag = max(simd_length(bounds.max - bounds.min), 1.0)
        let pad = max(2.0, diag * 0.05)

        let facePrism: BRepHandle
        if let extruded = OCCTKernel.extrudePlanarFace(
            brep,
            at: pointOnFace,
            tolerance: tolerance,
            normal: faceNormal,
            zMin: -(diag + pad),
            zMax: pad
        ) {
            facePrism = extruded
        } else {
            let basisNormal = simd_cross(face.basisX, face.basisY)
            let sign: Double = simd_dot(basisNormal, faceNormal) >= 0 ? 1 : -1
            let zMin = sign >= 0 ? -(diag + pad) : -pad
            let zMax = sign >= 0 ? pad : (diag + pad)
            guard let extruded = OCCTKernel.extrudeShape(
                outerLoop: face.outline,
                holes: OCCTKernel.polylineHoles(face.holes),
                zMin: zMin,
                zMax: zMax,
                origin: face.origin,
                xAxis: face.basisX,
                yAxis: face.basisY,
                normal: basisNormal
            ) else {
                return nil
            }
            facePrism = extruded
        }

        let rad = angleDegrees * .pi / 180.0
        let tiltedNormal = simd_normalize(cos(rad) * faceNormal + sin(rad) * neutralNormal)
        let uCross = simd_cross(axisDirection, tiltedNormal)
        guard simd_length(uCross) > 1e-12 else { return nil }
        let u = simd_normalize(uCross)
        let v = simd_normalize(simd_cross(tiltedNormal, u))
        let bodyCenter = (bounds.min + bounds.max) * 0.5
        let planeCenter = bodyCenter - simd_dot(bodyCenter - hinge, tiltedNormal) * tiltedNormal
        let span = diag * 4.0 + 20.0
        let placement = Transform3D(
            translation: planeCenter,
            rotation: simd_quatd(simd_double3x3(columns: (u, v, tiltedNormal))),
            scale: 1.0
        )
        guard let cuttingHalfBox = OCCTKernel.primitiveShape(
            .box(width: span, depth: span, height: span),
            placement: placement
        ) else {
            return nil
        }

        guard let cutter = OCCTKernel.boolean(
            facePrism,
            cuttingHalfBox,
            op: OCCTKernel.booleanOp(.intersect)
        ) else {
            return nil
        }
        guard case let .success(outcome) = OCCTKernel.booleanResult(
            brep,
            cutter,
            op: OCCTKernel.booleanOp(.subtract)
        ) else {
            return nil
        }
        guard outcome.solidCount == 1, OCCTKernel.volume(outcome.handle) > 1e-6 else {
            return nil
        }
        return outcome.handle
    }

    private static func anyPerpendicular(to normal: SIMD3<Double>) -> SIMD3<Double> {
        let seed = abs(normal.x) < 0.9 ? SIMD3<Double>(1, 0, 0) : SIMD3<Double>(0, 1, 0)
        return simd_normalize(simd_cross(normal, seed))
    }
}
