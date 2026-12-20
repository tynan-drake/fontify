import SwiftUI
import AppKit
import FontifyCore

/// Detailed inspector sidebar showing Typography (with live Top-3 CoreText match previews),
/// Layout & Spacing box model, and Colors & Surfaces with click-to-copy.
struct InspectorDetailView: View {
    let element: InspectedElement?
    let unit: MeasurementUnit
    let colorFormat: ColorFormat
    let onCopy: (String, String) -> Void

    var body: some View {
        ScrollView {
            if let element {
                VStack(alignment: .leading, spacing: 14) {
                    headerSection(element)
                    Divider()
                    typographySection(element)
                    Divider()
                    colorsSection(element)
                    Divider()
                    layoutSection(element)
                }
                .padding(14)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "viewfinder")
                        .font(.system(size: 28))
                        .foregroundStyle(.secondary)
                    Text("No Element Selected")
                        .font(.headline)
                    Text("Hover and click any detected element—or switch to Marquee to drag a custom region.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, minHeight: 260)
                .padding(20)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Header

    private func headerSection(_ el: InspectedElement) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(el.roleDescription)
                    .font(.headline)
                Spacer()
                Text(el.source.rawValue)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.15), in: Capsule())
                    .foregroundStyle(Color.accentColor)
            }

            if let app = el.appName {
                Text(app)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let text = el.textValue ?? el.title, !text.isEmpty {
                Text("\"\(text)\"")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .onTapGesture { onCopy(text, "Copied text") }
            }
        }
    }

    // MARK: - Typography

    private func typographySection(_ el: InspectedElement) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Typography", systemImage: "textformat")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if let conf = el.typography?.confidence {
                    confidencePill(conf)
                }
            }

            if let typo = el.typography {
                VStack(spacing: 6) {
                    if let family = typo.fontFamily {
                        copyRow(label: "Font Family", value: family)
                    } else if !typo.topMatches.isEmpty {
                        Text("No confident match. The font may not be installed on this Mac.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let sizePt = typo.sizePt {
                        copyRow(
                            label: typo.sizeIsExact && !typo.confidence.isExact ? "Font Size (exact)" : "Font Size",
                            value: unit.format(sizePt, scale: el.scaleFactor)
                        )
                    }
                    if let weight = typo.weight {
                        copyRow(label: "Weight", value: weight.labelWithWeight)
                    }
                    if let lh = typo.lineHeightPt {
                        copyRow(label: "Line Height", value: unit.format(lh, scale: el.scaleFactor))
                    }
                    if let tracking = typo.letterSpacingText {
                        copyRow(label: "Letter Spacing", value: tracking)
                    }
                    if typo.isItalic {
                        copyRow(label: "Style", value: "Italic")
                    }
                }

                if !typo.topMatches.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(typo.confidence.isExact ? "Detected Font" : "Closest Local Matches")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.top, 4)

                        let previewText = String((typo.textSample ?? el.textValue ?? "AaBbCc 123").prefix(22))
                        ForEach(typo.topMatches) { match in
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 5) {
                                        Text(match.familyName)
                                            .font(.system(size: 11.5, weight: .medium))
                                        if match.bundledInApp != nil {
                                            Text("App Font")
                                                .font(.system(size: 8.5, weight: .bold))
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1.5)
                                                .background(Color.teal.opacity(0.2), in: Capsule())
                                                .foregroundStyle(.teal)
                                        }
                                    }
                                    if let file = match.fontFileName {
                                        Text(file)
                                            .font(.system(size: 9.5, design: .monospaced))
                                            .foregroundStyle(.teal.opacity(0.85))
                                            .lineLimit(1)
                                    }
                                    Text(previewText)
                                        .font(Font(NSFont(name: match.postScriptName, size: 12) ?? .systemFont(ofSize: 12)))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Text(match.percentageText)
                                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(match.similarity >= 0.8 ? .green : .orange)
                            }
                            .padding(7)
                            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
                            .contentShape(Rectangle())
                            .onTapGesture {
                                onCopy(match.familyName, "Copied font")
                            }
                        }

                        if !typo.appBundledFamilies.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Bundled in \(el.appName ?? "App")")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.top, 4)
                                Text(typo.appBundledFamilies.joined(separator: " · "))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.teal)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            } else {
                Text("No text detected in this element.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Colors & Surfaces

    private func colorsSection(_ el: InspectedElement) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Colors & Surface", systemImage: "paintpalette")
                .font(.subheadline.weight(.semibold))

            if let surf = el.surface {
                VStack(spacing: 6) {
                    if let fg = surf.foreground {
                        colorRow(label: "Foreground / Text", color: fg)
                    }
                    if let bg = surf.background {
                        colorRow(label: "Background", color: bg)
                    }
                    if let ratio = surf.contrastRatio, let grade = surf.contrastGrade {
                        HStack {
                            Text("Contrast")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(String(format: "%.2f : 1", ratio))
                                .font(.system(size: 11.5, design: .monospaced))
                            Text(grade.rawValue)
                                .font(.system(size: 10, weight: .bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(gradeColor(grade).opacity(0.18), in: Capsule())
                                .foregroundStyle(gradeColor(grade))
                        }
                    }
                    if let border = surf.border {
                        colorRow(
                            label: "Border (\(unit.format(border.widthPt, scale: el.scaleFactor)))",
                            color: border.color
                        )
                    }
                    if let radius = surf.cornerRadiusPt {
                        HStack {
                            Text("Corner Radius")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(unit.format(radius, scale: el.scaleFactor))
                                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                            if let rConf = surf.cornerRadiusConfidence {
                                confidencePill(rConf)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            onCopy(unit.format(radius, scale: el.scaleFactor), "Copied radius")
                        }
                    }
                }
            } else {
                Text("No pixel surface data available.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Layout & Spacing

    private func layoutSection(_ el: InspectedElement) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Layout & Spacing", systemImage: "ruler")
                .font(.subheadline.weight(.semibold))

            let wStr = unit.format(el.frame.width, scale: el.scaleFactor)
            let hStr = unit.format(el.frame.height, scale: el.scaleFactor)
            let xStr = unit.format(el.frame.minX, scale: el.scaleFactor)
            let yStr = unit.format(el.frame.minY, scale: el.scaleFactor)

            VStack(spacing: 6) {
                copyRow(label: "Size", value: "\(wStr) × \(hStr)")
                copyRow(label: "Position", value: "x: \(xStr), y: \(yStr)")
                copyRow(label: "Scale", value: "@\(Int(el.scaleFactor))x")
            }

            if let insets = el.spacing?.parentInsets {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Parent Offsets")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)

                    // Visual CSS-style box diagram
                    VStack(spacing: 4) {
                        Text(unit.format(insets.top, scale: el.scaleFactor))
                            .font(.system(size: 10.5, design: .monospaced))
                        HStack {
                            Text(unit.format(insets.left, scale: el.scaleFactor))
                                .font(.system(size: 10.5, design: .monospaced))
                                .frame(width: 48, alignment: .trailing)
                            RoundedRectangle(cornerRadius: 5)
                                .fill(Color.accentColor.opacity(0.18))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5)
                                        .stroke(Color.accentColor, lineWidth: 1)
                                )
                                .overlay(
                                    Text("\(wStr) × \(hStr)")
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                )
                                .frame(height: 30)
                            Text(unit.format(insets.right, scale: el.scaleFactor))
                                .font(.system(size: 10.5, design: .monospaced))
                                .frame(width: 48, alignment: .leading)
                        }
                        Text(unit.format(insets.bottom, scale: el.scaleFactor))
                            .font(.system(size: 10.5, design: .monospaced))
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }

    // MARK: - Row Components

    private func copyRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .lineLimit(1)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture {
            onCopy(value, "Copied \(label.lowercased())")
        }
    }

    private func colorRow(label: String, color: RGBAColor) -> some View {
        let formatted = color.formatted(as: colorFormat)
        return HStack(spacing: 6) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            RoundedRectangle(cornerRadius: 4)
                .fill(Color(red: color.r, green: color.g, blue: color.b, opacity: color.a))
                .frame(width: 14, height: 14)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.primary.opacity(0.2), lineWidth: 0.75))
            Text(formatted)
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture {
            onCopy(formatted, "Copied color")
        }
    }

    private func confidencePill(_ conf: MeasurementConfidence) -> some View {
        Text(conf.badgeText)
            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background((conf.isExact ? Color.green : Color.orange).opacity(0.16), in: Capsule())
            .foregroundStyle(conf.isExact ? Color.green : Color.orange)
    }

    private func gradeColor(_ grade: ContrastGrade) -> Color {
        switch grade {
        case .aaa, .aa: return .green
        case .aaLarge: return .orange
        case .fail: return .red
        }
    }
}
