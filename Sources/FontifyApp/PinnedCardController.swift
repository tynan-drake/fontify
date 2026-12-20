import SwiftUI
import AppKit
import FontifyCore

/// Keeps the hover card on screen as its own small window, in the spot it was in when pinned.
@MainActor
final class PinnedCardController {
    private unowned let appState: AppState
    private var panel: NSPanel?

    // Fixed at pin time so the card doesn't wander as the cursor moves.
    private var elementFrame: CGRect = .zero
    private var cursor: CGPoint = .zero
    private var displayAXFrame: CGRect = .zero

    init(appState: AppState) {
        self.appState = appState
    }

    func show() {
        guard let element = appState.pinnedElement else { return }
        close()

        elementFrame = element.frame
        cursor = appState.cursorAXPoint
        displayAXFrame = Self.displayAXFrame(containing: cursor)

        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // Above the redline overlay, which would otherwise draw over the card.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let host = FirstClickHostingView(rootView: PinnedCardView(appState: appState) { [weak self] size in
            self?.place(size: size)
        })
        host.sizingOptions = []
        panel.contentView = host
        self.panel = panel

        place(size: host.fittingCardSize)
        panel.orderFrontRegardless()
    }

    func close() {
        panel?.orderOut(nil)
        panel = nil
        appState.pinnedCardAXFrame = nil
    }

    func setHidden(_ hidden: Bool) {
        if hidden {
            panel?.orderOut(nil)
        } else {
            panel?.orderFrontRegardless()
        }
    }

    /// Also runs when the card grows, as colors and fonts arrive after pinning.
    private func place(size: CGSize) {
        guard let panel, size.width > 0, size.height > 0 else { return }
        let origin = HUDPlacementLayout.origin(
            card: size,
            element: elementFrame.offsetBy(dx: -displayAXFrame.minX, dy: -displayAXFrame.minY),
            cursor: CGPoint(x: cursor.x - displayAXFrame.minX, y: cursor.y - displayAXFrame.minY),
            canvas: displayAXFrame.size
        )
        let axFrame = CGRect(origin: origin, size: size)
            .offsetBy(dx: displayAXFrame.minX, dy: displayAXFrame.minY)
        guard axFrame != appState.pinnedCardAXFrame else { return }
        panel.setFrame(AccessibilityInspector.axToCocoaRect(axFrame), display: true)
        panel.invalidateShadow()
        appState.pinnedCardAXFrame = axFrame
    }

    private static func displayAXFrame(containing axPoint: CGPoint) -> CGRect {
        // Flipping between AX and Cocoa coordinates is its own inverse.
        let frames = NSScreen.screens.map { AccessibilityInspector.axToCocoaRect($0.frame) }
        return frames.first { $0.contains(axPoint) } ?? frames.first ?? .zero
    }
}

/// Takes the first click even though the panel never becomes the key window.
private final class FirstClickHostingView: NSHostingView<PinnedCardView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    var fittingCardSize: CGSize {
        NSHostingController(rootView: rootView.card).sizeThatFits(in: CGSize(width: 10_000, height: 10_000))
    }
}

private struct PinnedCardView: View {
    let appState: AppState
    let onSizeChange: (CGSize) -> Void

    var body: some View {
        card
            .onGeometryChange(for: CGSize.self) { $0.size } action: { onSizeChange($0) }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// The card at its natural size, without the frame that fills the window.
    @ViewBuilder
    var card: some View {
        if let element = appState.pinnedElement {
            LiveHUDCard(
                element: element,
                unit: appState.preferredUnit,
                colorFormat: appState.colorFormat,
                isEnriching: appState.enrichingElementIDs.contains(element.id),
                pinnedActions: .init(
                    copy: { appState.copyToClipboard($0) },
                    unpin: { appState.clearPinnedElement() }
                )
            )
            .fixedSize()
        }
    }
}
