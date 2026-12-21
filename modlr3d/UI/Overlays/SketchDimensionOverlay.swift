//
//  SketchDimensionOverlay.swift
//  modlr3d
//
//  Light SwiftUI annotation layer for sketch dimensions (plan §C2, spec §2.2).
//  Draws a thin annotation line between the dimension's reference points and a
//  value label at the segment midpoint (projected from world space each camera
//  move via `cameraEpoch`). Tapping a label opens an inline numeric field;
//  committing sets the driving value and re-solves the sketch. Supports inline
//  arithmetic ("25.4/2") through `ExpressionEvaluator`.
//

import SwiftUI
import UIKit

// The Metal canvas has a fixed light gradient, even with dark UI chrome.
// Annotation ink follows that canvas, not the system foreground (white in dark mode).
struct SketchDimensionOverlay: View {
    @Bindable var viewModel: EditorViewModel
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.colorScheme) private var colorScheme
    @State private var diameterDragStarts: [String: CGPoint] = [:]
    @State private var diameterDragPreviews: [String: CGPoint] = [:]
    @State private var editorSize = CGSize(width: 280, height: 250)

    /// Leaders, arrowheads and values: black on the light canvas, white on
    /// the dark one (the viewport background follows the app's appearance).
    /// Values drawn on a white badge stay black.
    private var ink: Color { colorScheme == .dark ? .white : .black }

    var body: some View {
        // Reproject whenever the camera moves.
        let _ = viewModel.cameraEpoch
        // Dimensions used to be visible only while sketching, so leaving a
        // sketch hid the values that define it. `sketchDimensionLabels` now
        // decides what is visible — every sketch under "Always Show
        // Dimensions", otherwise the active and selected ones.
        //
        // Gate on the CONTENT, not the mode: this overlay is full-screen and
        // hit-testing, so rendering it while it has nothing to draw would put
        // an invisible layer over the viewport for taps to land in.
        let labels = viewModel.sketchDimensionLabels
        // Existence follows the MODE; hit-testing follows the content. Gating
        // existence on content tore this whole subtree down whenever the label
        // list went briefly empty — which it does mid-stroke, while a field
        // inside it was live. Keeping it mounted for the duration of a sketch
        // still avoids the invisible-layer problem, because an overlay with
        // nothing to draw simply stops taking taps.
        if viewModel.mode.isSketching || !labels.isEmpty {
            GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                ForEach(labels) { label in
                    labelView(label, in: geo.size)
                }
                // The editor lives HERE, not inside the ForEach. There is only
                // ever one, and building it per-label tied its identity — and
                // so its @State and @FocusState — to a row whose id is reused
                // ("candidate" is the same id for every freshly drawn shape).
                // Drawing a second shape therefore swapped the field's contents
                // underneath a live editing session and took the app down with
                // it. One field, one identity, outside the loop.
                if let worldAnchor = viewModel.pendingRectangleEditorAnchor ?? labels.first(where: {
                    $0.id == viewModel.editingDimension?.labelID
                })?.worldAnchor, let anchor = project(worldAnchor) {
                    DimensionField(viewModel: viewModel)
                        .id(viewModel.editingDimension?.sessionID)
                        .onGeometryChange(for: CGSize.self) { $0.size } action: { editorSize = $0 }
                        .position(editorPosition(anchor, in: geo.size))
                }
            }
            }
            .coordinateSpace(name: "SketchDimensionCanvas")
            .onChange(of: viewModel.selectedSketchEntityIDs) {
                diameterDragStarts.removeAll()
                diameterDragPreviews.removeAll()
            }
            .allowsHitTesting(!labels.isEmpty || viewModel.editingDimension != nil)
            // The Metal viewport is full-bleed; a SwiftUI overlay is safe-area
            // inset by default, which would draw every projected point ~85pt
            // below the geometry it annotates.
            // Keep container chrome full-bleed, but let the editor's available
            // height follow the software keyboard instead of placing it behind it.
            .ignoresSafeArea(.container)
        }
    }

    /// The constraint rail's horizontal footprint: the full rail on regular
    /// widths, its 44-pt menu button (plus margin) at compact width, and the
    /// bare margin outside a sketch.
    private var railInset: CGFloat {
        guard viewModel.mode.isSketching else { return 16 }
        return horizontalSizeClass == .compact ? 72 : 184
    }

    /// Keep a linear badge out from under the side controls: a line whose
    /// midpoint runs beneath the palette (either side) or the constraint rail
    /// used to put its badge there too, unreachable (QA-29, right-hand
    /// palette). The badge slides along its dimension line instead.
    private func badgeWithinCanvas(_ anchor: CGPoint, in size: CGSize) -> CGPoint {
        let palette: CGFloat = 96
        let rail = railInset
        let left = AppSettings.shared.paletteOnRight ? rail : palette
        let right = AppSettings.shared.paletteOnRight ? palette : rail
        let halfWidth: CGFloat = 40
        let low = left + halfWidth, high = size.width - right - halfWidth
        let x = high >= low ? min(max(anchor.x, low), high) : (low + high) / 2
        let y = min(max(anchor.y, 140), max(140, size.height - 110))
        return CGPoint(x: x, y: y)
    }

    /// Fit the entire editor between the drawing palette and constraint rail,
    /// not just its anchor. The old keyboard-era clamp hid the pad behind the
    /// rail and pulled bottom dimensions to the upper half of the canvas.
    private func editorPosition(_ anchor: CGPoint, in size: CGSize) -> CGPoint {
        let palette: CGFloat = 96
        let rail = railInset
        let left = AppSettings.shared.paletteOnRight ? rail : palette
        let right = AppSettings.shared.paletteOnRight ? palette : rail
        func fit(_ value: CGFloat, low: CGFloat, high: CGFloat) -> CGFloat {
            high >= low ? min(max(value, low), high) : (low + high) / 2
        }
        return CGPoint(
            x: fit(anchor.x, low: left + editorSize.width / 2,
                   high: size.width - right - editorSize.width / 2),
            y: fit(anchor.y, low: 170 + editorSize.height / 2,
                   high: size.height - 110 - editorSize.height / 2))
    }

    @ViewBuilder
    private func labelView(_ label: EditorViewModel.SketchDimensionLabel,
                           in size: CGSize) -> some View {
        if let anchor = project(label.worldAnchor),
           let start = project(label.worldStart),
           let end = project(label.worldEnd) {
            let arc = arcLeader(label)
            let lineAngle = lineAngleLayout(label, in: size)
            let isLinear = label.isStandaloneLineLength || label.isRectangleSize
            let interior = label.worldRectangleCenter.flatMap(project)
            // A dragged label (live preview, or a saved/selection-lived
            // placement) moves the whole leader, as native's does.
            // Pieces split into typed lets so older Swift compilers can
            // type-check this builder in time.
            let linearTextAnchor: CGPoint? = diameterDragPreviews[label.id]
                ?? label.worldLinearLabelAnchor.flatMap(project)
            let draggedLeader: CGFloat? = isLinear
                ? linearTextAnchor.flatMap {
                    SketchLinearDimensionLayout.leaderOffset(start: start, end: end, textAnchor: $0, awayFrom: interior)
                } : nil
            let defaultLeader: CGFloat = label.isProjectedLineLength ? 0 : (label.isRectangleSize ? 100 : 60)
            let linear = isLinear
                ? SketchLinearDimensionLayout.make(start: start, end: end,
                    leaderOffset: draggedLeader ?? defaultLeader,
                    awayFrom: interior) : nil
            let circleToolArmed: Bool = viewModel.mode.sketchTool == .circle
            let dimensioned: Bool = label.dimensionID != nil
                && (label.hasCircleRadiusDirection || circleToolArmed)
            let placingThisCircle: Bool = circleToolArmed
                && viewModel.selectedCircleCenterID == label.refs.first?.entityID
            let compactRadius: Bool = label.isCircleRadius && (dimensioned || placingThisCircle)
            let radial = label.isArcRadius
                ? radiusLeader(start, end, text: label.text, compact: compactRadius, in: size) : nil
            let diameter = label.kind == .diameter ? diameterLayout(start, end, anchor: anchor, text: label.text, sketchID: label.sketchID,
                manualAnchor: diameterDragPreviews[label.id] ?? label.worldDiameterLabelAnchor.flatMap(project), in: size) : nil
            // Leaders and the value badge are separate builders: as one
            // expression this view was too large for older Swift compilers.
            labelLeaders(label, start: start, end: end, arc: arc, lineAngle: lineAngle, radial: radial, diameter: diameter, linear: linear)
            labelBadge(label, in: size, anchor: anchor, start: start, end: end,
                       arc: arc, lineAngle: lineAngle, radial: radial, diameter: diameter, linear: linear)
        }
    }

    /// The leader lines and arrowheads of one dimension label.
    @ViewBuilder
    private func labelLeaders(
        _ label: EditorViewModel.SketchDimensionLabel, start: CGPoint, end: CGPoint,
        arc: (points: [CGPoint], anchor: CGPoint, rotation: Double)?,
        lineAngle: ProjectedLineAngle?,
        radial: (tail: CGPoint, anchor: CGPoint, rotation: Double)?,
        diameter: SketchDiameterDimensionLayout?,
        linear: SketchLinearDimensionLayout.Layout?
    ) -> some View {
        if let lineAngle {
            if !lineAngle.extensions.isEmpty {
                Path { path in
                    for segment in lineAngle.extensions {
                        path.move(to: segment.start)
                        path.addLine(to: segment.end)
                    }
                }
                .stroke(ink.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                .allowsHitTesting(false)
            }
            if lineAngle.arcPoints.count >= 2 {
                Path { path in
                    path.addLines(lineAngle.arcPoints)
                }
                .stroke(Color.blue.opacity(0.75), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                .allowsHitTesting(false)
            }
        } else if let arc {
            Path { path in
                path.addLines(arc.points)
                path.move(to: start)
                path.addLine(to: arc.points[0])
                path.move(to: end)
                path.addLine(to: arc.points[arc.points.count - 1])
            }
            .stroke(ink, lineWidth: 1)
            .allowsHitTesting(false)
            Path { path in
                addArrow(to: &path, tip: arc.points[0], toward: arc.points[1])
                addArrow(to: &path, tip: arc.points[arc.points.count - 1],
                         toward: arc.points[arc.points.count - 2])
            }
            .fill(ink)
            .allowsHitTesting(false)
        } else if let radial {
            Path { path in
                path.move(to: start)
                path.addLine(to: radial.tail)
            }
            .stroke(ink, lineWidth: 1)
            .allowsHitTesting(false)
            Path { path in
                addArrow(to: &path, tip: end, toward: radial.tail == end ? start : radial.tail)
            }
            .fill(ink)
            .allowsHitTesting(false)
        } else if let diameter {
            Path { path in
                path.move(to: diameter.start)
                path.addLine(to: diameter.tail)
            }
            .stroke(ink, lineWidth: 1)
            .allowsHitTesting(false)
            Path { path in
                let outside = diameter.tail != diameter.end
                let startBody = outside
                    ? CGPoint(x: 2 * diameter.start.x - diameter.end.x,
                              y: 2 * diameter.start.y - diameter.end.y) : diameter.end
                let endBody = outside ? diameter.tail : diameter.start
                addArrow(to: &path, tip: diameter.start, toward: startBody)
                addArrow(to: &path, tip: diameter.end, toward: endBody)
            }
            .fill(ink)
            .allowsHitTesting(false)
        } else if let linear {
            Path { path in
                path.move(to: label.worldLineStart.flatMap(project) ?? start)
                path.addLine(to: linear.start)
                path.addLine(to: linear.end)
                path.addLine(to: label.worldLineEnd.flatMap(project) ?? end)
            }
            .stroke(ink, lineWidth: 1)
            .allowsHitTesting(false)
            Path { path in
                addArrow(to: &path, tip: linear.start, toward: linear.end)
                addArrow(to: &path, tip: linear.end, toward: linear.start)
            }
            .fill(ink)
            .allowsHitTesting(false)
        } else if !label.isPolygonSideCount {
            Path { path in
                path.move(to: start)
                path.addLine(to: end)
            }
            .stroke(Color.blue.opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            .allowsHitTesting(false)
        }
    }

    /// The tappable value badge (and its distance-type menu) of one label.
    @ViewBuilder
    private func labelBadge(
        _ label: EditorViewModel.SketchDimensionLabel, in size: CGSize,
        anchor: CGPoint, start: CGPoint, end: CGPoint,
        arc: (points: [CGPoint], anchor: CGPoint, rotation: Double)?,
        lineAngle: ProjectedLineAngle?,
        radial: (tail: CGPoint, anchor: CGPoint, rotation: Double)?,
        diameter: SketchDiameterDimensionLayout?,
        linear: SketchLinearDimensionLayout.Layout?
    ) -> some View {
        let conflicting = label.dimensionID.map {
            viewModel.sketchConflictAttribution.dimensionIDs.contains($0)
        } ?? false
        if viewModel.editingDimension?.labelID == label.id {
            // Being edited: the leader line above still draws, but the
            // badge gives way to the field, which `body` positions.
            EmptyView()
        } else if let radial, label.isCircleRadius,
                  (viewModel.mode.sketchTool == .circle || label.hasCircleRadiusDirection),
                  let dimensionID = label.dimensionID,
                  viewModel.selectedDimensionID == dimensionID {
            radiusLockBadge(label, radial: radial, dimensionID: dimensionID, conflicting: conflicting)
        } else {
            // Stage-2 conflict attribution: a dimension the solver could
            // not satisfy paints red — dueling lengths are the archetypal
            // sketch conflict, and the value badge is where the user
            // looks first.
            valueButton(label, in: size, anchor: anchor, start: start, end: end,
                        arc: arc, lineAngle: lineAngle, radial: radial, diameter: diameter, linear: linear, conflicting: conflicting)
            if let linear, viewModel.canChooseLineDimensionKind(label) {
                distanceTypeMenu(label, linear: linear)
            }
        }
    }

    /// A selected circle radius: the value with its unlock padlock.
    private func radiusLockBadge(
        _ label: EditorViewModel.SketchDimensionLabel,
        radial: (tail: CGPoint, anchor: CGPoint, rotation: Double),
        dimensionID: UUID, conflicting: Bool
    ) -> some View {
        HStack(spacing: 0) {
            Button { viewModel.beginDimensionEdit(label) } label: {
                Text(label.text)
                    .font(.system(size: 16)).monospacedDigit()
                    .foregroundStyle(conflicting ? Color.red : Color.black)
                    .padding(.horizontal, 3).padding(.vertical, 1)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 2))
                    .overlay(RoundedRectangle(cornerRadius: 2).stroke(conflicting ? Color.red : Color.blue, lineWidth: 2))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(conflicting ? "DimensionLabelConflict" : "DimensionLabel")
            Button { viewModel.deleteDimension(dimensionID) } label: {
                Image(systemName: "lock.fill")
                    .font(.system(size: 13)).foregroundStyle(ink)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Unlock radius")
            .accessibilityIdentifier("CircleRadiusDimensionUnlock")
        }
        .overlay(alignment: .leading) {
            if label.hasExpression {
                Text("f(x)").font(.system(size: 13).italic())
                    .foregroundStyle(Color.gray).offset(x: -25)
                    .accessibilityHidden(true)
            }
        }
        .rotationEffect(.radians(radial.rotation))
        .position(radial.anchor)
    }

    /// The tappable value of a dimension, placed beside its leader.
    private func valueButton(
        _ label: EditorViewModel.SketchDimensionLabel, in size: CGSize,
        anchor: CGPoint, start: CGPoint, end: CGPoint,
        arc: (points: [CGPoint], anchor: CGPoint, rotation: Double)?,
        lineAngle: ProjectedLineAngle?,
        radial: (tail: CGPoint, anchor: CGPoint, rotation: Double)?,
        diameter: SketchDiameterDimensionLayout?,
        linear: SketchLinearDimensionLayout.Layout?, conflicting: Bool
    ) -> some View {
        let dragAnchor: CGPoint = diameter?.anchor ?? linear?.anchor ?? anchor
        let dragMask: GestureMask = diameter != nil || linear != nil ? .all : .none
        let fallback: CGPoint = linear.map { badgeWithinCanvas($0.anchor, in: size) }
            ?? anchor
        let placed: CGPoint = arc?.anchor ?? lineAngle?.labelAnchor ?? radial?.anchor ?? diameter?.anchor ?? fallback
        let position: CGPoint = label.isPolygonSideCount
            ? polygonCountAnchor(start: start, end: end, in: size) : placed
        return Button {
            viewModel.beginDimensionEdit(label)
        } label: {
            valueText(label, start: start, end: end, arc: arc, lineAngle: lineAngle, radial: radial, diameter: diameter, linear: linear, conflicting: conflicting)
        }
        .overlay(alignment: .leading) {
            if label.hasExpression {
                Text("f(x)")
                    .font(.system(size: 13).italic())
                    .foregroundStyle(Color.gray)
                    .offset(x: -25)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            }
        }
        .buttonStyle(.plain)
        .highPriorityGesture(diameterDrag(label, anchor: dragAnchor), including: dragMask)
        .position(position)
        .accessibilityIdentifier(
            conflicting ? "DimensionLabelConflict" : "DimensionLabel")
    }

    /// The value text itself, styled for the kind of dimension.
    @ViewBuilder
    private func valueText(
        _ label: EditorViewModel.SketchDimensionLabel, start: CGPoint, end: CGPoint,
        arc: (points: [CGPoint], anchor: CGPoint, rotation: Double)?,
        lineAngle: ProjectedLineAngle?,
        radial: (tail: CGPoint, anchor: CGPoint, rotation: Double)?,
        diameter: SketchDiameterDimensionLayout?,
        linear: SketchLinearDimensionLayout.Layout?, conflicting: Bool
    ) -> some View {
        if label.isPolygonSideCount {
            Text(label.text)
                .font(.system(size: 16))
                .monospacedDigit()
                .foregroundStyle(ink)
                .rotationEffect(.radians(Double(atan2(end.y - start.y, end.x - start.x)) - Double.pi / 2))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        } else if let lineAngle {
            Text(lineAngle.angleDegrees.formatted(.number.precision(.fractionLength(0...2))) + "°")
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5))
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(conflicting ? Color.red
                                : label.dimensionID == nil
                                ? Color.blue.opacity(0.4) : Color.blue,
                                lineWidth: conflicting ? 2 : 1)
                )
                .foregroundStyle(conflicting ? Color.red
                                 : label.dimensionID == nil
                                 ? Color.secondary : Color.blue)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        } else if let arc {
            Text(label.displayValue.formatted(.number.precision(.fractionLength(0...2))) + "°")
                .font(.system(size: 16))
                .monospacedDigit()
                .foregroundStyle(conflicting ? Color.red : ink)
                .rotationEffect(.radians(arc.rotation))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        } else if let radial {
            Text(label.text)
                .font(.system(size: 16))
                .monospacedDigit()
                .foregroundStyle(conflicting ? Color.red : ink)
                .rotationEffect(.radians(radial.rotation))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        } else if let diameter {
            Text(label.text)
                .font(.system(size: 16))
                .monospacedDigit()
                .foregroundStyle(conflicting ? Color.red : ink)
                .fixedSize()
                .rotationEffect(.radians(diameter.rotation))
                .frame(width: diameter.targetSize.width, height: diameter.targetSize.height)
                .contentShape(DiameterValueHitShape(center: CGPoint(
                    x: (start.x + end.x) / 2 - diameter.anchor.x + diameter.targetSize.width / 2,
                    y: (start.y + end.y) / 2 - diameter.anchor.y + diameter.targetSize.height / 2)))
        } else if let linear {
            let selectedCornerSize = label.isRectangleSize && label.dimensionID != nil &&
                viewModel.selectedDimensionID == label.dimensionID &&
                viewModel.selectedMigratedRectangleCornerMarker != nil
            Text(label.text)
                .font(.system(size: 16))
                .monospacedDigit()
                .foregroundStyle(conflicting ? Color.red : (selectedCornerSize ? Color.black : ink))
                .padding(.horizontal, selectedCornerSize ? 3 : 0)
                .padding(.vertical, selectedCornerSize ? 1 : 0)
                .background {
                    if selectedCornerSize {
                        RoundedRectangle(cornerRadius: 2).fill(Color.white)
                    }
                }
                .overlay {
                    if selectedCornerSize {
                        RoundedRectangle(cornerRadius: 2)
                            .stroke(conflicting ? Color.red : Color.blue, lineWidth: 2)
                    }
                }
                .rotationEffect(.radians(linear.rotation))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        } else {
        Text(label.text)
            .font(.caption.weight(.semibold))
            .monospacedDigit()
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5))
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .stroke(conflicting ? Color.red
                            : label.dimensionID == nil
                            ? Color.blue.opacity(0.4) : Color.blue,
                            lineWidth: conflicting ? 2 : 1)
            )
            .foregroundStyle(conflicting ? Color.red
                             : label.dimensionID == nil
                             ? Color.secondary : Color.blue)
            // Keep the visual badge compact but give finger taps
            // a real hit region, including its padded corners.
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
    }

    /// Absolute / Horizontal / Vertical chooser beside a line length.
    @ViewBuilder
    private func distanceTypeMenu(
        _ label: EditorViewModel.SketchDimensionLabel,
        linear: SketchLinearDimensionLayout.Layout
    ) -> some View {
        let font = UIFont.monospacedDigitSystemFont(ofSize: 16, weight: .regular)
        let textWidth: CGFloat = (label.text as NSString).size(withAttributes: [.font: font]).width
        let offset: CGFloat = textWidth / 2 + 24
        let rotation: CGFloat = CGFloat(linear.rotation)
        let badge = CGPoint(x: linear.anchor.x - cos(rotation) * offset,
                            y: linear.anchor.y - sin(rotation) * offset)
        let icon: String = label.kind == .vertical ? "arrow.up.and.down"
            : (label.kind == .horizontal ? "arrow.left.and.right" : "arrow.up.right.and.arrow.down.left")
        Menu {
            ForEach(viewModel.dimensionKindChoices, id: \.rawValue) { kind in
                distanceKindButton(kind, label: label)
            }
        } label: {
            Image(systemName: icon)
                .font(.system(size: 13)).foregroundStyle(ink)
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("Distance Type")
        .accessibilityIdentifier("LineDistanceTypeBadge")
        .position(badge)
    }

    private func distanceKindButton(
        _ kind: DimensionKind, label: EditorViewModel.SketchDimensionLabel
    ) -> some View {
        let title: String = kind == .distance ? "Absolute" : (kind == .horizontal ? "Horizontal" : "Vertical")
        let mark: String = kind == label.kind ? "checkmark" : ""
        return Button {
            viewModel.chooseLineDimensionKind(kind, label: label)
        } label: {
            Label(title, systemImage: mark)
        }
        .accessibilityIdentifier("LineDistanceType-" + kind.rawValue)
    }

    private func polygonCountAnchor(start: CGPoint, end: CGPoint, in size: CGSize) -> CGPoint {
        let length = max(1, hypot(end.x - start.x, end.y - start.y))
        return CGPoint(x: min(max(96, end.x + (end.x - start.x) / length * 24), size.width - 96),
                       y: min(max(140, end.y + (end.y - start.y) / length * 24), size.height - 140))
    }

    /// The sampled native radius leader leaves the arc's start endpoint and
    /// continues outward. Shorten the extension near the viewport edge so its
    /// explicit dimension control remains reachable.
    private func radiusLeader(_ center: CGPoint, _ tip: CGPoint, text: String, compact: Bool, in size: CGSize)
        -> (tail: CGPoint, anchor: CGPoint, rotation: Double)? {
        let dx = tip.x - center.x, dy = tip.y - center.y
        let length = hypot(dx, dy)
        guard length > 1 else { return nil }
        let ux = dx / length, uy = dy / length
        if compact {
            // Native Circle construction keeps the value over center-to-rim,
            // including after a numeric commit while Circle remains armed.
            var angle = atan2(Double(dy), Double(dx))
            if angle > .pi / 2 { angle -= .pi }
            else if angle < -.pi / 2 { angle += .pi }
            return (tip, CGPoint(x: (center.x + tip.x) / 2 + CGFloat(sin(angle)) * 20,
                                 y: (center.y + tip.y) / 2 - CGFloat(cos(angle)) * 20), angle)
        }
        var extensionLength: CGFloat = 220
        let rail: CGFloat = railInset
        let left: CGFloat = AppSettings.shared.paletteOnRight ? rail : 96
        let right: CGFloat = AppSettings.shared.paletteOnRight ? 96 : rail
        let textWidth = (text as NSString).size(withAttributes: [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 16, weight: .regular)
        ]).width
        // Reserve the rotated value's half-width, not just the leader endpoint.
        let horizontalInset = max(22, abs(ux) * textWidth / 2 + abs(uy) * 12)
        let bounds = CGRect(x: left + horizontalInset, y: 140,
                            width: max(1, size.width - left - right - 2 * horizontalInset),
                            height: max(1, size.height - 210))
        if ux > 0.001 { extensionLength = min(extensionLength, (bounds.maxX - tip.x) / ux) }
        if ux < -0.001 { extensionLength = min(extensionLength, (bounds.minX - tip.x) / ux) }
        if uy > 0.001 { extensionLength = min(extensionLength, (bounds.maxY - tip.y) / uy) }
        if uy < -0.001 { extensionLength = min(extensionLength, (bounds.minY - tip.y) / uy) }
        extensionLength = max(0, extensionLength)
        let tail = CGPoint(x: tip.x + ux * extensionLength, y: tip.y + uy * extensionLength)
        var rotation = atan2(Double(dy), Double(dx))
        if abs(dx) < length * 0.01 { rotation = -.pi / 2 }
        else if rotation > .pi / 2 { rotation -= .pi }
        else if rotation < -.pi / 2 { rotation += .pi }
        let anchor = CGPoint(x: tip.x + ux * extensionLength * 0.75 + CGFloat(sin(rotation)) * 20,
                             y: tip.y + uy * extensionLength * 0.75 - CGFloat(cos(rotation)) * 20)
        return (tail, anchor, rotation)
    }

    private func diameterLayout(_ start: CGPoint, _ end: CGPoint, anchor: CGPoint,
                                text: String, sketchID: SketchID, manualAnchor: CGPoint?, in size: CGSize) -> SketchDiameterDimensionLayout? {
        let rail: CGFloat = viewModel.mode.isSketching ? 184 : 16
        let left = AppSettings.shared.paletteOnRight ? rail : 96
        let right = AppSettings.shared.paletteOnRight ? 96 : rail
        let bounds = CGRect(x: left, y: 140, width: max(1, size.width - left - right),
                            height: max(1, size.height - 250))
        let width = (text as NSString).size(withAttributes: [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 16, weight: .regular)
        ]).width
        // A projected oblique circle is an ellipse: do not invent vertical
        // rim points from its horizontal projected radius.
        let headOn = viewModel.session.document.sketches.first(where: { $0.id == sketchID })
            .map { (viewModel.cameraControl?.offAxisDegrees(to: $0.plane) ?? 90) < 1.1 } ?? false
        return SketchDiameterDimensionLayout.make(start: start, end: end, anchor: anchor,
            clearance: 20,
            available: bounds, textWidth: width, allowVertical: headOn, manualAnchor: manualAnchor,
            preferVertical: viewModel.mode.sketchTool != .circle
                && viewModel.selectedCircleCenterID == nil && viewModel.retainedCircleCenterReadoutID == nil)
    }

    private func diameterDrag(_ label: EditorViewModel.SketchDimensionLabel,
                              anchor: CGPoint) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named("SketchDimensionCanvas"))
            .onChanged { value in
                guard let sketch = viewModel.session.document.sketches.first(where: { $0.id == label.sketchID }),
                      (viewModel.cameraControl?.offAxisDegrees(to: sketch.plane) ?? 90) < 1.1 else { return }
                if diameterDragStarts[label.id] == nil { diameterDragStarts[label.id] = anchor }
                let origin = diameterDragStarts[label.id] ?? anchor
                diameterDragPreviews[label.id] = CGPoint(x: origin.x + value.translation.width,
                                                         y: origin.y + value.translation.height)
            }
            .onEnded { _ in
                defer {
                    diameterDragStarts[label.id] = nil
                    diameterDragPreviews[label.id] = nil
                }
                guard let point = diameterDragPreviews[label.id],
                      let sketch = viewModel.session.document.sketches.first(where: { $0.id == label.sketchID }),
                      let origin = project(sketch.plane.toWorld(.zero)),
                      let axisX = project(sketch.plane.toWorld(SIMD2(1, 0))),
                      let axisY = project(sketch.plane.toWorld(SIMD2(0, 1))),
                      let center = project((label.worldStart + label.worldEnd) / 2) else { return }
                // Invert the head-on projected sketch basis. The saved offset
                // follows its circle through camera zoom and translation.
                let ax = axisX.x - origin.x, ay = axisX.y - origin.y
                let bx = axisY.x - origin.x, by = axisY.y - origin.y
                let determinant = ax * by - ay * bx
                guard abs(determinant) > 0.00001 else { return }
                let dx = point.x - center.x, dy = point.y - center.y
                let offset = SIMD2(Double((dx * by - dy * bx) / determinant),
                                   Double((ax * dy - ay * dx) / determinant))
                viewModel.moveDimensionLabel(label, offset: offset)
            }
    }

    /// Native sweep leaders sit outside the arc with radial extensions and
    /// inward-facing arrowheads, rather than joining the endpoints by a chord.
    private func arcLeader(_ label: EditorViewModel.SketchDimensionLabel)
        -> (points: [CGPoint], anchor: CGPoint, rotation: Double)? {
        guard let worldCenter = label.worldArcCenter,
              let center = project(worldCenter), label.worldArcPoints.count > 2 else { return nil }
        let projected = label.worldArcPoints.compactMap(project)
        guard projected.count == label.worldArcPoints.count else { return nil }
        func offset(_ point: CGPoint, by distance: CGFloat) -> CGPoint {
            let dx = point.x - center.x, dy = point.y - center.y
            let length = hypot(dx, dy)
            guard length > 0.001 else { return point }
            return CGPoint(x: point.x + dx / length * distance,
                           y: point.y + dy / length * distance)
        }
        let middle = projected.count / 2
        let before = projected[middle - 1], after = projected[middle + 1]
        var rotation = atan2(Double(after.y - before.y), Double(after.x - before.x))
        // Follow the tangent while keeping text upright on either half of a turn.
        if rotation > .pi / 2 { rotation -= .pi }
        if rotation < -.pi / 2 { rotation += .pi }
        return (projected.map { offset($0, by: 60) },
                // Keep the angle's touch target beyond the radial handle. Native's
                // sampled semicircle puts its angle text outside the leader.
                offset(projected[middle], by: viewModel.selectedSingleArc != nil ? 80 : 40), rotation)
    }

    private func addArrow(to path: inout Path, tip: CGPoint, toward point: CGPoint) {
        let dx = point.x - tip.x, dy = point.y - tip.y
        let length = hypot(dx, dy)
        guard length > 0.001 else { return }
        let x = dx / length, y = dy / length
        path.move(to: tip)
        path.addLine(to: CGPoint(x: tip.x + x * 12 - y * 3,
                                y: tip.y + y * 12 + x * 3))
        path.addLine(to: CGPoint(x: tip.x + x * 12 + y * 3,
                                y: tip.y + y * 12 - x * 3))
        path.closeSubpath()
    }

    private struct ProjectedLineAngle {
        let arcPoints: [CGPoint]
        let extensions: [SketchAngleDimensionLayout.ScreenSegment]
        let labelAnchor: CGPoint
        let angleDegrees: Double
    }

    private func lineAngleLayout(_ label: EditorViewModel.SketchDimensionLabel, in size: CGSize)
        -> ProjectedLineAngle? {
        guard label.kind == .angle,
              let plane = label.sketchPlane,
              let line1 = label.angleLine1,
              let line2 = label.angleLine2 else { return nil }
        let palette: CGFloat = 96
        let rail = railInset
        let left = AppSettings.shared.paletteOnRight ? rail : palette
        let right = AppSettings.shared.paletteOnRight ? palette : rail
        let safeBounds = CGRect(
            x: left,
            y: 140,
            width: max(1, size.width - left - right),
            height: max(1, size.height - 250)
        )
        let viewportBounds = CGRect(origin: .zero, size: size)

        // Compute a stable world-space arc radius (~40pt on screen) from the
        // midpoint between the two line segments so zooming/orbiting near the
        // intersection never explodes the radius.
        let refLocal = ((line1.start + line1.end) + (line2.start + line2.end)) * 0.25
        let arcRadiusWorld: Double
        if let p0 = project(plane.toWorld(refLocal)),
           let px = project(plane.toWorld(refLocal + SIMD2<Double>(1, 0))),
           let py = project(plane.toWorld(refLocal + SIMD2<Double>(0, 1))) {
            let sx = hypot(px.x - p0.x, px.y - p0.y)
            let sy = hypot(py.x - p0.x, py.y - p0.y)
            let pxPerUnit = Double(max(sx, sy))
            if pxPerUnit > 1e-4 {
                arcRadiusWorld = 40.0 / pxPerUnit
            } else {
                arcRadiusWorld = max(simd_distance(line1.start, line1.end), simd_distance(line2.start, line2.end)) * 0.25
            }
        } else {
            arcRadiusWorld = max(simd_distance(line1.start, line1.end), simd_distance(line2.start, line2.end)) * 0.25
        }

        guard let planeLayout = SketchAngleDimensionLayout.makePlane(
            line1: line1,
            line2: line2,
            arcRadius: max(arcRadiusWorld, 1e-4)
        ) else { return nil }

        // Only draw the coplanar dashed arc when the true intersection projects
        // in front of the camera and within the viewport bounds — never clamp a
        // screen-space circle into a corner away from the lines.
        let worldIntersection = plane.toWorld(planeLayout.intersection)
        let projectedIntersection = project(worldIntersection)
        let intersectionInView = projectedIntersection.map { viewportBounds.contains($0) } ?? false

        let arcPoints: [CGPoint]
        if intersectionInView {
            let projected = planeLayout.arcPoints.compactMap { project(plane.toWorld($0)) }
            arcPoints = projected.count == planeLayout.arcPoints.count ? projected : []
        } else {
            arcPoints = []
        }

        // Clip dashed extension lines to the viewport so off-screen extensions
        // never jump or produce extreme coordinates. Only emit extensions when
        // both endpoints project cleanly in front of the camera.
        let extensions: [SketchAngleDimensionLayout.ScreenSegment] = planeLayout.extensions.compactMap { seg in
            guard let s = project(plane.toWorld(seg.start)),
                  let e = project(plane.toWorld(seg.end)) else { return nil }
            return SketchAngleDimensionLayout.clipSegment(start: s, end: e, to: viewportBounds)
        }

        let rawBadge: CGPoint
        if intersectionInView, let p = project(plane.toWorld(planeLayout.labelAnchor)) {
            rawBadge = p
        } else if let fallback = project(plane.toWorld(planeLayout.fallbackLabelAnchor)) {
            rawBadge = fallback
        } else if let p = project(label.worldAnchor) {
            rawBadge = p
        } else {
            return nil
        }
        let labelAnchor = SketchAngleDimensionLayout.clamp(rawBadge, to: safeBounds, inset: 24)
        return ProjectedLineAngle(
            arcPoints: arcPoints,
            extensions: extensions,
            labelAnchor: labelAnchor,
            angleDegrees: planeLayout.angleRadians * 180.0 / .pi
        )
    }

    private func project(_ world: SIMD3<Double>) -> CGPoint? {
        viewModel.cameraControl?.worldToScreenPoint(world)
    }
}

/// The inline numeric editor shown in place of a dimension label while editing.
/// The dimension editor: the value, then the pad that edits it.
///
/// The system keyboard is deliberately NOT raised. A dimension is typed with a
/// thumb while the other hand holds the model, and the iPad keyboard covers the
/// half of the screen the sketch is on — which is why `clearOfKeyboard` had to
/// exist at all. The pad is compact and sits with the value. The keyboard key
/// hands over to the real thing when someone wants to type a variable name or
/// a function, which a ten-key cannot express.
private struct DimensionField: View {
    @Bindable var viewModel: EditorViewModel
    private var usingSystemKeyboard: Bool {
        get { viewModel.dimensionUsesSystemKeyboard }
        nonmutating set { viewModel.dimensionUsesSystemKeyboard = newValue }
    }
    private var acceptsHardwareInput: Bool {
        usingSystemKeyboard || viewModel.editingDimension?.hardwareInitiated == true
    }
    @FocusState private var focused: Bool

    /// The text lives on `editingDimension`, not in `@State`. The overlay
    /// rebuilds its labels on every camera move and document revision, and a
    /// view-local copy is discarded whenever that changes this view's identity —
    /// which silently swallowed keypad taps. The edit session owns the text.
    /// What a variable minted from this field would be called. It is named
    /// after the quantity ("length1"); the kind is the closest thing we have.
    private var suggestedVariableName: String {
        switch viewModel.editingDimension?.kind {
        case .radius: "radius"
        case .diameter: "diameter"
        case .angle: "angle"
        default: "length"
        }
    }

    /// View-local, deliberately. A `Binding` that wrote straight into
    /// `editingDimension` put an `@Observable` write on the TextField's update
    /// path: a render could write, invalidating the view that had just produced
    /// it, and the app spun until the watchdog killed it — no crash log, just a
    /// relaunch onto the gallery. (The swallowed keypad taps that first sent me
    /// to a model-backed binding were `contentShape`, not state.)
    @State private var text: String = ""
    @State private var initialValueSelected = true

    var body: some View {
        content
            // This editor selects its own seed (and must not select a digit
            // typed on a hardware keyboard), so the app-wide hook stands down.
            .onDisappear { NumericFieldAutoSelect.suppressed = false }
            .onAppear {
                NumericFieldAutoSelect.suppressed = true
                text = viewModel.editingDimension?.text ?? ""
                initialValueSelected = viewModel.editingDimension?.hardwareInitiated != true
                if acceptsHardwareInput { focused = true }
            }
            .onChange(of: text) { _, value in
                // Seeding a reopened keyboard editor is not a user keystroke.
                if usingSystemKeyboard, value != viewModel.editingDimension?.text {
                    initialValueSelected = false
                }
                if let sessionID = viewModel.editingDimension?.sessionID {
                    viewModel.updateDimensionDraft(value, sessionID: sessionID)
                }
            }
            // A second shape reopens the field under the SAME label id
            // ("candidate"), so `onAppear` does not fire again — re-seed when
            // the edit itself moves.
            .onChange(of: viewModel.editingDimension?.labelID) { _, _ in
                text = viewModel.editingDimension?.text ?? ""
            }
            .onChange(of: viewModel.editingDimension?.refs.count) { _, _ in
                text = viewModel.editingDimension?.text ?? ""
            }
    }

    private var content: some View {
        VStack(spacing: 6) {
            valueRow
            if !usingSystemKeyboard {
                NumericKeypad(
                    text: $text,
                    isLocked: viewModel.editingDimension?.dimensionID != nil,
                    lockEnabled: viewModel.canToggleDimensionLock(text),
                    initialValueSelected: $initialValueSelected,
                    onToggleLock: { viewModel.toggleDimensionLock(text) },
                    onCommit: { viewModel.commitDimensionEdit(text) },
                    onSwitchToSystemKeyboard: {
                        usingSystemKeyboard = true
                        focused = true
                    }
                )
                .overlay(alignment: .topTrailing) {
                    if let message = viewModel.editingDimension?.validationMessage {
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(Color.black)
                            .padding(10)
                            .frame(width: 244, alignment: .leading)
                            .background(Color(red: 0.98, green: 0.92, blue: 0.69),
                                        in: RoundedRectangle(cornerRadius: 6))
                            .accessibilityIdentifier("DimensionValidationMessage")
                            .allowsHitTesting(false)
                    }
                }
            }
            if usingSystemKeyboard, let message = viewModel.editingDimension?.validationMessage {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(Color.black)
                    .padding(8)
                    .frame(width: 244)
                    .background(Color(red: 0.98, green: 0.92, blue: 0.69),
                                in: RoundedRectangle(cornerRadius: 6))
                    .accessibilityIdentifier("DimensionValidationMessage")
            }
        }
    }

    /// Retain the whole ordinary expression instead of scrolling it inside the
    /// old fixed 96-point slot. Very long formulas still scroll; the bounded
    /// width lets editorPosition keep the entire row clear of the side rails.
    private var expressionWidth: CGFloat {
        let font = UIFont.systemFont(ofSize: 16, weight: .semibold)
        let measured = (text as NSString).size(withAttributes: [.font: font]).width
        return min(320, max(192, ceil(measured) + 20))
    }

    private var valueRow: some View {
        HStack(spacing: 4) {
            // A real TextField either way: with the pad it is a display that
            // shows the caret and takes hardware-keyboard keys, and it is the
            // same element the UI suite reads the value from.
            TextField("", text: $text)
                .keyboardType(.numbersAndPunctuation)
                .autocorrectionDisabled()
                .frame(width: expressionWidth)
                .focused($focused)
                // While the pad is the input method the field is a READOUT: it
                // must not take taps (that would raise the system keyboard the
                // pad exists to replace) and it must not join the focus system.
                .allowsHitTesting(acceptsHardwareInput)
                .focusable(acceptsHardwareInput)
                .submitLabel(.done)
                .onSubmit {
                    let sessionID = viewModel.editingDimension?.sessionID
                    viewModel.commitDimensionEdit(text)
                    if viewModel.editingDimension?.validationMessage != nil {
                        // Return normally resigns UIKit focus. A rejected draft
                        // stays editable without an extra tap, as in native.
                        focused = false
                        DispatchQueue.main.async {
                            if acceptsHardwareInput,
                               viewModel.editingDimension?.sessionID == sessionID {
                                focused = true
                            }
                        }
                    }
                }
                .accessibilityIdentifier("DimensionField")
                .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidBeginEditingNotification)) { notification in
                    guard usingSystemKeyboard, initialValueSelected,
                          let field = notification.object as? UITextField,
                          field.text == text else { return }
                    // SwiftUI establishes the caret after the begin-editing
                    // notification. Select only this editor's untouched seed
                    // after that focus turn; real drafts keep their insertion point.
                    DispatchQueue.main.async {
                        guard field.isFirstResponder, initialValueSelected,
                              field.text == text else { return }
                        field.selectAll(nil)
                    }
                }

            Group {
                // A variables affordance sits in the value field itself,
                // left of the keyboard toggle: it offers to mint a variable from
                // what you typed, and to reference one you already have.
                Menu {
                    let current = text
                    Button("Create “\(suggestedVariableName) = \(current)”") {
                        if let name = viewModel.createVariable(
                            holding: current, preferredName: suggestedVariableName) {
                            text = name
                        }
                    }
                    .disabled(current.trimmingCharacters(in: .whitespaces).isEmpty)

                    let names = viewModel.variableNames
                    if names.isEmpty {
                        Text("No available variables")
                    } else {
                        Section("Variables") {
                            ForEach(names, id: \.self) { name in
                                Button(name) { text = name }
                            }
                        }
                    }
                } label: {
                    Image(systemName: "function")
                        .foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("DimensionVariables")
            }

            if !usingSystemKeyboard {
                Button {
                    usingSystemKeyboard = true
                    focused = true
                } label: {
                    Image(systemName: "keyboard")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("DimensionSystemKeyboard")
            } else {
                Button {
                    focused = false
                    usingSystemKeyboard = false
                } label: {
                    Image(systemName: "123.rectangle")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Numeric keypad")
                .accessibilityIdentifier("DimensionNumericKeyboard")
                // With the system keyboard up the pad is gone, so the commit
                // control has to live here instead.
                Button {
                    viewModel.commitDimensionEdit(text)
                } label: {
                    Image(systemName: "checkmark.circle.fill")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("DimensionCommit")
            }
        }
        .font(.system(size: 16, weight: .semibold))
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(Color(uiColor: .systemBackground), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.blue, lineWidth: 2))
    }
}

/// A padded diameter value must not take the center's touch/drag. Retain the
/// value's target everywhere else, including manually displaced labels.
private struct DiameterValueHitShape: Shape {
    var center: CGPoint
    func path(in rect: CGRect) -> Path {
        let cut = rect.intersection(CGRect(x: center.x - 10, y: center.y - 10, width: 20, height: 20))
        var path = Path()
        guard !cut.isNull, !cut.isEmpty else { path.addRect(rect); return path }
        for region in [
            CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: cut.minY - rect.minY),
            CGRect(x: rect.minX, y: cut.maxY, width: rect.width, height: rect.maxY - cut.maxY),
            CGRect(x: rect.minX, y: cut.minY, width: cut.minX - rect.minX, height: cut.height),
            CGRect(x: cut.maxX, y: cut.minY, width: rect.maxX - cut.maxX, height: cut.height)
        ] where !region.isEmpty { path.addRect(region) }
        return path
    }
}
