import Foundation

/// Pure choice of the sketch hint pill's title and instruction, so the view
/// holds no branching and the rules are unit-testable.
enum SketchHint {
    /// The armed tool's name (with its mode for the mode tools); nil with no tool.
    static func title(tool: SketchTool?, lineArcMode: LineArcMode,
                      splineType: SplineType, rectangleType: RectangleType) -> String? {
        guard let tool else { return nil }
        switch tool {
        case .line:
            switch lineArcMode {
            case .automatic: return L("Line, Automatic")
            case .line: return L("Line")
            case .arc: return L("Arc")
            }
        case .arc: return L("Arc")
        case .spline: return L("\(splineType.title) Spline")
        case .rect: return L("\(rectangleType.title) Rectangle")
        case .circle: return SketchToolIconKind.circle.railTitle
        case .ellipse: return SketchToolIconKind.ellipse.railTitle
        case .polygon: return SketchToolIconKind.polygon.railTitle
        case .trim: return L("Trim")
        case .text: return L("Text")
        case .project: return SketchToolIconKind.project.railTitle
        case .offset: return SketchToolIconKind.offsetEdge.railTitle
        }
    }

    /// The instruction beside the title. Mode tools show their own text; every
    /// other case shows `status` (nil when there is nothing specific to say).
    static func instruction(tool: SketchTool?, lineArcInstruction: String,
                            splineInstruction: String, rectangleInstruction: String,
                            status: String?) -> String? {
        switch tool {
        case .line, .arc: return lineArcInstruction
        case .spline: return splineInstruction
        case .rect: return rectangleInstruction
        default: return status
        }
    }

    /// The glyph for the armed tool (the current mode for mode tools).
    static func iconKind(tool: SketchTool?, lineArcMode: LineArcMode,
                         splineType: SplineType, rectangleType: RectangleType) -> SketchToolIconKind? {
        guard let tool else { return nil }
        switch tool {
        case .line: return .lineArc(lineArcMode)
        case .arc: return .lineArc(.arc)
        case .spline: return .spline(splineType)
        case .rect: return .rectangle(rectangleType)
        case .circle: return .circle
        case .ellipse: return .ellipse
        case .polygon: return .polygon
        // Trim and Text use SF Symbols (`systemImage(tool:)`), not custom glyphs.
        case .trim, .text: return nil
        case .project: return .project
        case .offset: return .offsetEdge
        }
    }

    /// The SF Symbol for armed tools that have no custom glyph.
    static func systemImage(tool: SketchTool?) -> String? {
        switch tool {
        case .trim: "scissors"
        case .text: "textformat"
        default: nil
        }
    }
}
