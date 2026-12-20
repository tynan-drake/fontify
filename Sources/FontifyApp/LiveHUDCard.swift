import SwiftUI
import FontifyCore

/// Places the HUD card beside the hovered element. Kept separate from the canvas so that cursor
/// moves only re-place the card instead of redrawing every redline.
struct LiveHUDOverlay: View {
    let appState: AppState
    let element: InspectedElement
    /// The hovered element in this display's local coordinates.
    let elementRect: CGRect
    let displayOrigin: CGPoint

    var body: some View {
        HUDPlacementLayout(
            elementRect: elementRect,
            cursor: CGPoint(
                x: appState.cursorAXPoint.x - displayOrigin.x,
                y: appState.cursorAXPoint.y - displayOrigin.y
            ),
            avoiding: appState.pinnedCardAXFrame?.offsetBy(dx: -displayOrigin.x, dy: -displayOrigin.y)
        ) {
            LiveHUDCard(
                element: element,
                unit: appState.preferredUnit,
                colorFormat: appState.colorFormat,
                isEnriching: appState.enrichingElementIDs.contains(element.id)
            )
        }
        .allowsHitTesting(false)
    }
}

/// Positions a single card near `elementRect` using the card's real size, which varies with
/// the number of properties shown and how many of them wrap.
struct HUDPlacementLayout: Layout {
    let elementRect: CGRect
    let cursor: CGPoint
    var avoiding: CGRect?

    private static let gap: CGFloat = 16
    private static let screenMargin: CGFloat = 12

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let card = subviews.first else { return }
        let size = card.sizeThatFits(.unspecified)
        let origin = Self.origin(card: size, element: elementRect, cursor: cursor, canvas: bounds.size, avoiding: avoiding)
        card.place(
            at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
            anchor: .topLeading,
            proposal: .unspecified
        )
    }

    /// Prefers right of the element, then left, below, and above. When none has room, the card
    /// has to cover the element, so it docks to the half of the screen the cursor isn't in.
    /// Spots that would overlap `avoiding` (the pinned card) are used only as a last resort.
    static func origin(
        card: CGSize,
        element: CGRect,
        cursor: CGPoint,
        canvas: CGSize,
        avoiding: CGRect? = nil
    ) -> CGPoint {
        let maxX = canvas.width - card.width - screenMargin
        let maxY = canvas.height - card.height - screenMargin
        var candidates: [CGPoint] = []

        if element.maxX + gap <= maxX {
            candidates.append(CGPoint(x: element.maxX + gap, y: element.minY))
        }
        if element.minX - gap - card.width >= screenMargin {
            candidates.append(CGPoint(x: element.minX - gap - card.width, y: element.minY))
        }
        if element.maxY + gap <= maxY {
            candidates.append(CGPoint(x: element.midX - card.width / 2, y: element.maxY + gap))
        }
        if element.minY - gap - card.height >= screenMargin {
            candidates.append(CGPoint(x: element.midX - card.width / 2, y: element.minY - gap - card.height))
        }
        let cursorIsLeft = cursor.x < canvas.width / 2
        candidates.append(CGPoint(x: cursorIsLeft ? maxX : screenMargin, y: element.minY))
        if let avoiding {
            candidates.append(CGPoint(x: avoiding.maxX + gap, y: element.minY))
            candidates.append(CGPoint(x: avoiding.minX - gap - card.width, y: element.minY))
            candidates.append(CGPoint(x: cursorIsLeft ? screenMargin : maxX, y: element.minY))
        }

        // Clamp inside the screen, keeping the top visible if the card is taller than it.
        let clamped = candidates.map {
            CGPoint(x: max(screenMargin, min($0.x, maxX)), y: max(screenMargin, min($0.y, maxY)))
        }
        guard let avoiding else { return clamped[0] }
        return clamped.first { !CGRect(origin: $0, size: card).intersects(avoiding) } ?? clamped[0]
    }
}

/// Floating readout for the hovered or pinned element: one property per line, grouped into sections.
/// Long values wrap; nothing is truncated.
struct LiveHUDCard: View {
    let element: InspectedElement
    let unit: MeasurementUnit
    let colorFormat: ColorFormat
    let isEnriching: Bool
    /// Set on the pinned card, which takes clicks: rows copy their value and the badge unpins.
    var pinnedActions: PinnedActions?

    struct PinnedActions {
        let copy: (String) -> Void
        let unpin: () -> Void
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            divider
            boxModelSection
            if hasAppearance {
                divider
                appearanceSection
            }
            if element.typography != nil || isEnriching {
                divider
                textSection
            }
            divider
            sourceSection
            divider
            hints
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 11)
        .frame(width: 290)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(HUDPalette.background)
                .strokeBorder(.white.opacity(0.10), lineWidth: 1)
        )
        // The pinned card is a real window, which draws its own shadow.
        .shadow(color: .black.opacity(pinnedActions == nil ? 0.35 : 0), radius: 14, y: 6)
        .environment(\.hudCopy, pinnedActions?.copy)
    }

    // MARK: - Sections

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(element.roleDescription)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(HUDPalette.heading)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            ProgressView()
                .controlSize(.mini)
                .colorScheme(.dark)
                .opacity(isEnriching ? 1 : 0)
            badge
        }
    }

    @ViewBuilder
    private var badge: some View {
        if let pinnedActions {
            Button(action: pinnedActions.unpin) { badgeLabel("Esc to unpin") }
                .buttonStyle(.plain)
        } else {
            badgeLabel("P to pin")
        }
    }

    private func badgeLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(HUDPalette.muted)
            .fixedSize()
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(.white.opacity(0.06))
                    .strokeBorder(.white.opacity(0.12), lineWidth: 1)
            )
            .contentShape(Rectangle())
    }

    private var boxModelSection: some View {
        section("Box Model") {
            HUDRow(icon: "arrow.left.and.right", name: "width", value: format(element.frame.width), color: HUDPalette.number)
            HUDRow(icon: "arrow.up.and.down", name: "height", value: format(element.frame.height), color: HUDPalette.number)
            if let border = element.surface?.border {
                HUDRow(icon: "square.dashed", name: "border-width", value: format(border.widthPt), color: HUDPalette.number)
            }
            if let radius = element.surface?.cornerRadiusPt {
                HUDRow(icon: "app", name: "border-radius", value: format(radius), color: HUDPalette.number)
            }
        }
    }

    private var hasAppearance: Bool {
        guard let surface = element.surface else { return false }
        return surface.foreground != nil || surface.background != nil || surface.border != nil
    }

    @ViewBuilder
    private var appearanceSection: some View {
        if let surface = element.surface {
            section("Appearance") {
                if let foreground = surface.foreground {
                    colorRow(icon: "character", name: "color", color: foreground)
                }
                if let background = surface.background {
                    colorRow(icon: "square.fill", name: "background", color: background)
                }
                if let border = surface.border {
                    colorRow(icon: "square", name: "border-color", color: border.color)
                }
                if let ratio = surface.contrastRatio, let grade = surface.contrastGrade {
                    HUDRow(
                        icon: "circle.lefthalf.filled",
                        name: "contrast",
                        value: String(format: "%.1f:1 %@", ratio, grade.rawValue),
                        color: contrastColor(grade)
                    )
                }
            }
        }
    }

    private var textSection: some View {
        section("Text") {
            if let typo = element.typography {
                HUDRow(
                    icon: "textformat",
                    name: "font-family",
                    value: typo.fontFamily ?? (isEnriching ? "Identifying…" : "No confident match"),
                    color: typo.fontFamily == nil ? HUDPalette.muted : HUDPalette.string
                )
                if let size = typo.sizePt {
                    HUDRow(icon: "textformat.size", name: "font-size", value: format(size), color: HUDPalette.number)
                }
                if let weight = typo.weight {
                    HUDRow(icon: "bold", name: "font-weight", value: weight.labelWithWeight, color: HUDPalette.keyword)
                }
                if typo.isItalic {
                    HUDRow(icon: "italic", name: "font-style", value: "italic", color: HUDPalette.keyword)
                }
                if let lineHeight = typo.lineHeightPt {
                    HUDRow(icon: "arrow.up.and.down.text.horizontal", name: "line-height", value: format(lineHeight), color: HUDPalette.number)
                }
                if let spacing = typo.letterSpacingText {
                    HUDRow(icon: "arrow.left.and.right.text.vertical", name: "letter-spacing", value: spacing, color: HUDPalette.number)
                }
                if typo.topMatches.first?.bundledInApp != nil {
                    HUDRow(icon: "shippingbox", name: "font-source", value: "App Font", color: HUDPalette.keyword)
                }
                HUDRow(
                    icon: "checkmark.seal",
                    name: "confidence",
                    value: typo.confidence.badgeText,
                    color: typo.confidence.isExact ? HUDPalette.string : HUDPalette.number
                )
            } else {
                HUDRow(icon: "textformat", name: "font-family", value: "Identifying…", color: HUDPalette.muted)
            }
        }
    }

    private var sourceSection: some View {
        section("Element") {
            if let app = element.appName {
                HUDRow(icon: "macwindow", name: "app", value: app, color: HUDPalette.string)
            }
            if element.layerCount > 1 {
                HUDRow(
                    icon: "square.3.layers.3d",
                    name: "layer",
                    value: "\(element.hierarchyDepth + 1) of \(element.layerCount)",
                    color: HUDPalette.number
                )
                if let path = element.layerBreadcrumb {
                    HUDRow(icon: "list.bullet.indent", name: "path", value: path, color: HUDPalette.value)
                }
            }
            HUDRow(icon: "scope", name: "source", value: element.source.rawValue, color: HUDPalette.keyword)
        }
    }

    /// Non-breaking spaces keep each shortcut whole if the line wraps.
    private var hints: some View {
        Text("↑↓\u{00A0}Layers   ←→\u{00A0}Siblings   Space\u{00A0}Click   F\u{00A0}Freeze")
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(HUDPalette.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Building blocks

    private var divider: some View {
        Rectangle().fill(.white.opacity(0.10)).frame(height: 1)
    }

    private func section(_ title: String, @ViewBuilder rows: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(HUDPalette.muted)
            rows()
        }
    }

    private func colorRow(icon: String, name: String, color: RGBAColor) -> some View {
        HUDRow(icon: icon, name: name, value: color.formatted(as: colorFormat), color: HUDPalette.value, swatch: color)
    }

    private func format(_ points: Double) -> String {
        unit.format(points, scale: element.scaleFactor)
    }

    private func contrastColor(_ grade: ContrastGrade) -> Color {
        switch grade {
        case .aaa, .aa: return HUDPalette.string
        case .aaLarge: return HUDPalette.number
        case .fail: return HUDPalette.failure
        }
    }
}

/// One `name: value` line. The value wraps within its own column.
private struct HUDRow: View {
    let icon: String
    let name: String
    let value: String
    let color: Color
    var swatch: RGBAColor?

    @Environment(\.hudCopy) private var copy
    @State private var copyCount = 0
    @State private var showsCopied = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: showsCopied ? "checkmark" : icon)
                .font(.system(size: 11))
                .foregroundStyle(showsCopied ? HUDPalette.string : HUDPalette.muted)
                .frame(width: 16)
                .padding(.trailing, 2)
            Text("\(name):")
                .foregroundStyle(HUDPalette.value)
                .fixedSize()
            if let swatch {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color(red: swatch.r, green: swatch.g, blue: swatch.b, opacity: swatch.a))
                    .strokeBorder(.white.opacity(0.28), lineWidth: 1)
                    .frame(width: 13, height: 13)
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1.5 }
            }
            Text(value)
                .foregroundStyle(color)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 13))
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            guard let copy else { return }
            copy(value)
            copyCount += 1
        }
        .task(id: copyCount) {
            guard copyCount > 0 else { return }
            showsCopied = true
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { showsCopied = false }
        }
    }
}

private extension EnvironmentValues {
    /// Copies a row's value. `nil` on the hover card, which doesn't take clicks.
    @Entry var hudCopy: ((String) -> Void)?
}

/// Syntax-highlighting style colors: each hue marks a kind of value.
private enum HUDPalette {
    static let background = Color(red: 0.110, green: 0.110, blue: 0.118)
    static let heading = Color(white: 0.72)
    static let muted = Color(white: 0.58)
    static let value = Color(white: 0.93)
    static let number = Color(red: 0.90, green: 0.75, blue: 0.48)
    static let string = Color(red: 0.60, green: 0.78, blue: 0.47)
    static let keyword = Color(red: 0.84, green: 0.52, blue: 0.93)
    static let failure = Color(red: 0.90, green: 0.43, blue: 0.46)
}
