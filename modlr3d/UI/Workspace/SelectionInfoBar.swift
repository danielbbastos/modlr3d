//
//  SelectionInfoBar.swift
//  modlr3d
//
//  Bottom selection readings (spec §16.3): the distance between two bodies,
//  area + perimeter for a face, length/radius for sketch shapes. Read-only —
//  values come from EditorViewModel.visibleSelectionReadings. It sits in the
//  free gap between the corner clusters and folds to fit it: all rows, then
//  the key reading with a chevron, then its value, then a ruler icon. A
//  folded bar opens a card of every row above itself.
//

import SwiftUI

struct SelectionInfoBar: View {
    @Bindable var viewModel: EditorViewModel

    @State private var cardOpen = false

    /// Height the folded variants (buttons) keep, for the card's offset.
    private static let foldedHeight: CGFloat = 44

    var body: some View {
        let rows = viewModel.visibleSelectionReadings
        ZStack {
            if !rows.isEmpty {
                bar(rows)
            }
        }
        // A different selection (or none) closes the card.
        .onChange(of: Subject(
            bodies: viewModel.selection, shapes: viewModel.selectedSketchEntityIDs,
            face: viewModel.toolGeneration, labels: rows.map(\.label))) { _, _ in cardOpen = false }
    }

    /// What the readings are about. A newly picked face reads the same rows
    /// as the last one, but arms a tool of its own.
    private struct Subject: Equatable {
        var bodies: Set<BodyID>
        var shapes: Set<UUID>
        var face: Int
        var labels: [String]
    }

    @ViewBuilder
    private func bar(_ rows: [EditorViewModel.MeasurementRow]) -> some View {
        let key = EditorViewModel.MeasurementRow.keyReading(of: rows) ?? rows[0]
        ViewThatFits(in: .horizontal) {
            full(rows)
                .onAppear { cardOpen = false }
            if rows.count > 1 {
                folded(rows, key: key) {
                    HStack(spacing: 6) {
                        Text(key.label).font(.caption).foregroundStyle(.barLabel)
                        Text(key.value).font(.callout.weight(.medium)).monospacedDigit()
                        chevron
                    }
                }
            }
            folded(rows, key: key) {
                HStack(spacing: 6) {
                    Text(key.value).font(.callout.weight(.medium)).monospacedDigit()
                    chevron
                }
            }
            folded(rows, key: key) {
                Image(systemName: "ruler").font(.callout.weight(.medium))
            }
        }
    }

    private var chevron: some View {
        Image(systemName: cardOpen ? "chevron.down" : "chevron.up")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.secondary)
    }

    /// Variant 1: every row, as a capsule.
    private func full(_ rows: [EditorViewModel.MeasurementRow]) -> some View {
        HStack(spacing: 20) {
            ForEach(rows) { row in
                HStack(spacing: 6) {
                    Text(row.label)
                        .font(.caption)
                        .foregroundStyle(.barLabel)
                    Text(row.value)
                        .font(.callout.weight(.medium))
                        .monospacedDigit()
                }
            }
        }
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
        // SwiftUI forwards it to the texts, so not on `body`: there it would
        // replace the folded button's and the card's own identifiers.
        .accessibilityIdentifier("SelectionInfoBar")
    }

    /// Variants 2–4: a button that opens the card of every row above it.
    private func folded(_ rows: [EditorViewModel.MeasurementRow], key: EditorViewModel.MeasurementRow,
                        @ViewBuilder label: () -> some View) -> some View {
        Button {
            cardOpen.toggle()
        } label: {
            label()
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
                .frame(minHeight: Self.foldedHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("SelectionInfoBarFold")
        .accessibilityLabel(cardOpen ? "Hide readings" : "Show all readings")
        .accessibilityValue("\(key.label) \(key.value)")
        // The card floats above the pill: it resizes and moves nothing.
        .overlay(alignment: .bottom) {
            if cardOpen {
                card(rows)
                    .fixedSize()
                    .offset(y: -(Self.foldedHeight + 6))
            }
        }
    }

    private func card(_ rows: [EditorViewModel.MeasurementRow]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(rows) { row in
                HStack(spacing: 16) {
                    Text(row.label)
                        .font(.caption)
                        .foregroundStyle(.barLabel)
                    Spacer(minLength: 0)
                    Text(row.value)
                        .font(.callout.weight(.medium))
                        .monospacedDigit()
                }
            }
        }
        .lineLimit(1)
        .frame(minWidth: 160)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("SelectionInfoBarCard")
    }
}
