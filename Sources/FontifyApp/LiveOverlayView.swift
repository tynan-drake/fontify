import SwiftUI
import FontifyCore

/// Renders the transparent live inspection overlay (bounding boxes, Figma-style spacing redlines,
/// and floating HUD readout card) for a single display.
struct LiveOverlayCanvasView: View {
    let appState: AppState
    let displayAXFrame: CGRect

    var body: some View {
        ZStack(alignment: .topLeading) {
            if appState.isPassThroughActive {
                // Clean unobstructed screen while holding Space, with a subtle top status pill
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 8, height: 8)
                    Text("Interact Mode · Release Space to Resume Inspect")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(
                    Capsule()
                        .fill(Color.black.opacity(0.82))
                        .overlay(Capsule().stroke(Color.green.opacity(0.7), lineWidth: 1))
                )
                .shadow(color: .black.opacity(0.3), radius: 8, y: 3)
                .position(x: displayAXFrame.width / 2, y: 54)
            } else {
                Canvas { ctx, _ in
                    drawOverlay(ctx: &ctx)
                }
                .allowsHitTesting(false)

                // Floating HUD card near the hovered element. The pinned element already has its own card.
                if let hovered = appState.hoveredElement,
                   hovered.id != appState.pinnedElement?.id,
                   displayAXFrame.intersects(hovered.frame) {
                    LiveHUDOverlay(
                        appState: appState,
                        element: hovered,
                        elementRect: toLocal(hovered.frame),
                        displayOrigin: displayAXFrame.origin
                    )
                }
            }
        }
        .frame(width: displayAXFrame.width, height: displayAXFrame.height)
    }

    private func toLocal(_ axRect: CGRect) -> CGRect {
        CGRect(
            x: axRect.minX - displayAXFrame.minX,
            y: axRect.minY - displayAXFrame.minY,
            width: axRect.width,
            height: axRect.height
        )
    }

    private func toLocal(_ axPoint: CGPoint) -> CGPoint {
        CGPoint(
            x: axPoint.x - displayAXFrame.minX,
            y: axPoint.y - displayAXFrame.minY
        )
    }

    private func drawOverlay(ctx: inout GraphicsContext) {
        let hovered = appState.hoveredElement
        let pinned = appState.pinnedElement

        // 1. Parent container subtle dashed outline
        if let hovered, let parentAX = hovered.spacing?.parentFrame, displayAXFrame.intersects(parentAX) {
            let parentLocal = toLocal(parentAX)
            let path = Path(parentLocal)
            ctx.stroke(
                path,
                with: .color(Color.white.opacity(0.45)),
                style: StrokeStyle(lineWidth: 1, dash: [4, 4])
            )
        }

        // 2. Pinned element highlight (purple)
        if let pinned, displayAXFrame.intersects(pinned.frame) {
            let r = toLocal(pinned.frame)
            let path = Path(r)
            ctx.fill(path, with: .color(Color.purple.opacity(0.08)))
            ctx.stroke(path, with: .color(Color.purple), lineWidth: 2)
        }

        // 3. Hovered element highlight (vibrant blue)
        if let hovered, displayAXFrame.intersects(hovered.frame) {
            let r = toLocal(hovered.frame)
            let path = Path(r)
            ctx.fill(path, with: .color(Color.accentColor.opacity(0.09)))
            ctx.stroke(path, with: .color(Color(red: 0.04, green: 0.52, blue: 1.0)), lineWidth: 1.75)

            // Corner dimension tag on top-left of hovered box
            let dimText = "\(appState.preferredUnit.format(hovered.frame.width, scale: hovered.scaleFactor)) × \(appState.preferredUnit.format(hovered.frame.height, scale: hovered.scaleFactor))"
            drawPillLabel(
                ctx: &ctx,
                text: dimText,
                at: CGPoint(x: r.minX + 46, y: max(14, r.minY - 12)),
                background: Color(red: 0.04, green: 0.52, blue: 1.0)
            )
        }

        // 4. Spacing redline guides:
        //    If an element is pinned and we hover another, show distances between pinned <-> hovered!
        //    Otherwise show hovered element's parent/sibling spacing guides.
        let guides: [SpacingGuide]
        if let pinned, let hovered, pinned.id != hovered.id {
            guides = SpacingInfo.guidesBetween(source: pinned.frame, target: hovered.frame)
        } else {
            guides = hovered?.spacing?.guides ?? []
        }

        for guide in guides {
            let s = toLocal(guide.start)
            let e = toLocal(guide.end)
            guard displayAXFrame.size.width > 0 else { continue }

            var line = Path()
            line.move(to: s)
            line.addLine(to: e)
            ctx.stroke(line, with: .color(Color(red: 1.0, green: 0.23, blue: 0.19)), lineWidth: 1.25)

            // End caps
            let cap: CGFloat = 3.5
            var caps = Path()
            if guide.axis == .horizontal {
                caps.move(to: CGPoint(x: s.x, y: s.y - cap))
                caps.addLine(to: CGPoint(x: s.x, y: s.y + cap))
                caps.move(to: CGPoint(x: e.x, y: e.y - cap))
                caps.addLine(to: CGPoint(x: e.x, y: e.y + cap))
            } else {
                caps.move(to: CGPoint(x: s.x - cap, y: s.y))
                caps.addLine(to: CGPoint(x: s.x + cap, y: s.y))
                caps.move(to: CGPoint(x: e.x - cap, y: e.y))
                caps.addLine(to: CGPoint(x: e.x + cap, y: e.y))
            }
            ctx.stroke(caps, with: .color(Color(red: 1.0, green: 0.23, blue: 0.19)), lineWidth: 1.25)

            let scale = hovered?.scaleFactor ?? 2.0
            let labelText = appState.preferredUnit.format(guide.distancePt, scale: scale)
            let mid = CGPoint(x: (s.x + e.x) / 2, y: (s.y + e.y) / 2)
            drawPillLabel(
                ctx: &ctx,
                text: labelText,
                at: mid,
                background: Color(red: 0.92, green: 0.20, blue: 0.18)
            )
        }
    }

    private func drawPillLabel(ctx: inout GraphicsContext, text: String, at center: CGPoint, background: Color) {
        let resolved = ctx.resolve(
            Text(text)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
        )
        let size = resolved.measure(in: CGSize(width: 200, height: 30))
        let pillRect = CGRect(
            x: center.x - size.width / 2 - 5,
            y: center.y - size.height / 2 - 2,
            width: size.width + 10,
            height: size.height + 4
        )
        let pillPath = Path(roundedRect: pillRect, cornerRadius: 4)
        ctx.fill(pillPath, with: .color(background))
        ctx.draw(resolved, at: center, anchor: .center)
    }
}
