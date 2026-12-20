import SwiftUI
import AppKit
import CoreGraphics
import FontifyCore

/// Manages transparent click-through overlay panels across all displays during Live Inspection,
/// uses a CGEventTap to freeze clicks into underlying apps (with Hold-Space pass-through),
/// and coordinates fast AX hits + async pixel enrichment.
@MainActor
final class LiveOverlayController {
    private unowned let appState: AppState
    private var overlayWindows: [NSWindow] = []

    // Event tap for swallowing clicks & hotkeys (and Hold-Space pass-through)
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var isPassThroughHeld: Bool = false

    // Fallback monitors (used if tap creation fails, plus smooth mouse move tracking)
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var globalScrollMonitor: Any?

    private var enrichTask: Task<Void, Never>?
    private var enrichTaskElementID: String?
    private var lastElementID: String?
    private var lastInspectTimestamp: CFTimeInterval = 0
    private var lastMouseCocoaLocation: CGPoint = .zero
    private var enrichedCache: [String: InspectedElement] = [:]

    init(appState: AppState) {
        self.appState = appState
    }

    func start() {
        stop()
        isPassThroughHeld = false
        appState.isPassThroughActive = false
        createOverlayWindows()
        installEventTap()
        installMoveMonitors()
        handleMouseMove(cocoaLocation: NSEvent.mouseLocation, force: true)
    }

    func stop() {
        enrichTask?.cancel()
        enrichTask = nil
        enrichTaskElementID = nil
        appState.enrichingElementIDs.removeAll()

        uninstallEventTap()

        if let m = globalMouseMonitor { NSEvent.removeMonitor(m); globalMouseMonitor = nil }
        if let m = localMouseMonitor { NSEvent.removeMonitor(m); localMouseMonitor = nil }
        if let m = globalScrollMonitor { NSEvent.removeMonitor(m); globalScrollMonitor = nil }

        for win in overlayWindows {
            win.orderOut(nil)
            win.close()
        }
        overlayWindows.removeAll()
        lastElementID = nil
        enrichedCache.removeAll()
        isPassThroughHeld = false
        appState.isPassThroughActive = false
    }

    // MARK: - Overlay Windows

    private func createOverlayWindows() {
        for screen in NSScreen.screens {
            let panel = NSPanel(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.level = .screenSaver
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.sharingType = .none // Exclude from ScreenCaptureKit!
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

            let screenAXFrame = screenAXRect(for: screen)
            let rootView = LiveOverlayCanvasView(
                appState: appState,
                displayAXFrame: screenAXFrame
            )
            panel.contentView = NSHostingView(rootView: rootView)
            panel.setFrame(screen.frame, display: true)
            panel.orderFrontRegardless()
            overlayWindows.append(panel)
        }
    }

    private func screenAXRect(for screen: NSScreen) -> CGRect {
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        let f = screen.frame
        return CGRect(
            x: f.minX,
            y: primaryHeight - f.maxY,
            width: f.width,
            height: f.height
        )
    }

    // MARK: - CGEventTap (Click Freezing + Hold-Space Pass-Through)

    private func installEventTap() {
        let eventTypes: [CGEventType] = [
            .leftMouseDown,
            .leftMouseUp,
            .leftMouseDragged,
            .rightMouseDown,
            .rightMouseUp,
            .rightMouseDragged,
            .otherMouseDown,
            .otherMouseUp,
            .keyDown,
            .keyUp
        ]
        let mask: CGEventMask = eventTypes.reduce(0) { acc, eventType in
            acc | (CGEventMask(1) << eventType.rawValue)
        }

        let userInfo = Unmanaged.passUnretained(self).toOpaque()

        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let controller = Unmanaged<LiveOverlayController>.fromOpaque(refcon).takeUnretainedValue()
            return controller.handleTapEvent(type: type, event: event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: userInfo
        ) else {
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.eventTap = tap
        self.runLoopSource = source
    }

    private func uninstallEventTap() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        eventTap = nil
    }

    /// Runs on the main run loop (since runLoopSource is added to CFRunLoopGetMain).
    private func handleTapEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard appState.isLiveInspecting else {
            return Unmanaged.passUnretained(event)
        }

        // 1. Keyboard events
        if type == .keyDown || type == .keyUp {
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))

            // Hold Spacebar -> temporarily unfreeze clicks & pass through to underlying app
            if keyCode == 49 { // Space
                let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                if type == .keyDown {
                    if !isRepeat && !isPassThroughHeld {
                        isPassThroughHeld = true
                        appState.isPassThroughActive = true
                    }
                } else {
                    if isPassThroughHeld {
                        isPassThroughHeld = false
                        appState.isPassThroughActive = false
                        handleMouseMove(cocoaLocation: NSEvent.mouseLocation, force: true)
                    }
                }
                return nil // Swallow Space so it never types into underlying apps
            }

            // While holding Space, let other keys pass through normally
            if isPassThroughHeld {
                return Unmanaged.passUnretained(event)
            }

            // P pins or unpins the hovered element. Leave ⌘P and friends to the underlying app,
            // and ignore auto-repeat so holding the key doesn't toggle the pin back and forth.
            if keyCode == 35, type == .keyDown,
               event.flags.isDisjoint(with: [.maskCommand, .maskControl, .maskAlternate]) {
                if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                    appState.togglePinForHoveredElement()
                }
                return nil
            }

            // Fontify Live Inspect shortcuts (swallowed so they don't leak into underlying apps)
            let handledKeyCodes: Set<UInt16> = [53, 33, 30, 126, 125, 123, 124, 3]
            if type == .keyDown {
                if handleKeyCode(keyCode) {
                    return nil
                }
            } else if handledKeyCodes.contains(keyCode) {
                return nil
            }

            return Unmanaged.passUnretained(event)
        }

        // 2. Mouse click / drag events
        // If holding Space -> pass through completely unmodified!
        if isPassThroughHeld {
            return Unmanaged.passUnretained(event)
        }

        // Always allow clicking inside Fontify's own interactive windows (Pinned Card, Inspector Window, Menu Bar Popover)
        let axLocation = event.location
        if isPointInsideOwnInteractiveWindow(axPoint: axLocation) {
            return Unmanaged.passUnretained(event)
        }

        // Otherwise, we are frozen in Live Inspect mode:
        // all clicks/drags are swallowed so the underlying app is untouched!
        return nil
    }

    private func isPointInsideOwnInteractiveWindow(axPoint: CGPoint) -> Bool {
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        let cocoaPt = CGPoint(x: axPoint.x, y: primaryHeight - axPoint.y)

        for window in NSApp.windows where window.isVisible {
            // Skip our full-screen transparent overlay panels
            if overlayWindows.contains(where: { $0 === window }) {
                continue
            }
            if window.frame.contains(cocoaPt) {
                return true
            }
        }
        return false
    }

    // MARK: - Mouse Move & Scroll Monitors

    private func installMoveMonitors() {
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
            let loc = NSEvent.mouseLocation
            Task { @MainActor [weak self] in
                self?.handleMouseMove(cocoaLocation: loc)
            }
        }

        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
            let loc = NSEvent.mouseLocation
            Task { @MainActor [weak self] in
                self?.handleMouseMove(cocoaLocation: loc)
            }
            return event
        }

        // Option + Scroll to step up/down parent hierarchy
        globalScrollMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.scrollWheel]) { [weak self] event in
            guard event.modifierFlags.contains(.option) else { return }
            let dy = event.scrollingDeltaY
            guard abs(dy) > 1.5 else { return }
            Task { @MainActor [weak self] in
                guard let self, self.appState.isLiveInspecting, !self.isPassThroughHeld else { return }
                if dy > 0 {
                    self.appState.parentOffset = min(self.appState.parentOffset + 1, 12)
                } else {
                    self.appState.parentOffset = max(self.appState.parentOffset - 1, 0)
                }
                self.handleMouseMove(cocoaLocation: NSEvent.mouseLocation, force: true)
            }
        }
    }

    @discardableResult
    private func handleKeyCode(_ keyCode: UInt16) -> Bool {
        guard appState.isLiveInspecting else { return false }
        let maxLayer = max(0, (appState.hoveredElement?.layerCount ?? 1) - 1)
        switch keyCode {
        case 53: // Escape
            if appState.pinnedElement != nil {
                appState.clearPinnedElement()
            } else {
                appState.stopLiveInspection()
            }
            return true
        case 33, 126: // '[' or Up Arrow -> step OUT to parent layer
            appState.parentOffset = min(appState.parentOffset + 1, maxLayer)
            appState.siblingOffset = 0
            handleMouseMove(cocoaLocation: NSEvent.mouseLocation, force: true)
            return true
        case 30, 125: // ']' or Down Arrow -> step IN deeper to child layer
            appState.parentOffset = max(appState.parentOffset - 1, 0)
            appState.siblingOffset = 0
            handleMouseMove(cocoaLocation: NSEvent.mouseLocation, force: true)
            return true
        case 123: // Left Arrow -> previous sibling at current layer
            appState.siblingOffset -= 1
            handleMouseMove(cocoaLocation: NSEvent.mouseLocation, force: true)
            return true
        case 124: // Right Arrow -> next sibling at current layer
            appState.siblingOffset += 1
            handleMouseMove(cocoaLocation: NSEvent.mouseLocation, force: true)
            return true
        case 3: // 'F' -> Freeze to Screenshot Inspector
            appState.freezeCurrentScreen()
            return true
        default:
            return false
        }
    }

    private func handleMouseMove(cocoaLocation: CGPoint, force: Bool = false) {
        guard appState.isLiveInspecting, !isPassThroughHeld else { return }

        let now = CACurrentMediaTime()
        if !force && (now - lastInspectTimestamp) < (1.0 / 60.0) {
            return
        }
        lastInspectTimestamp = now

        // If the user moves the mouse noticeably to a new spot, reset layer/sibling navigation back to deepest leaf
        if !force {
            let movedDist = hypot(cocoaLocation.x - lastMouseCocoaLocation.x, cocoaLocation.y - lastMouseCocoaLocation.y)
            if movedDist > 12 {
                appState.parentOffset = 0
                appState.siblingOffset = 0
                lastMouseCocoaLocation = cocoaLocation
            }
        } else {
            lastMouseCocoaLocation = cocoaLocation
        }

        let axPoint = AccessibilityInspector.cocoaToAXPoint(cocoaLocation)
        appState.cursorAXPoint = axPoint

        // Over the pinned card there is nothing to inspect, so don't leave a stale hover card up.
        if appState.pinnedElement != nil, appState.pinnedCardAXFrame?.contains(axPoint) == true {
            appState.hoveredElement = nil
            return
        }

        let scale = backingScale(atCocoaPoint: cocoaLocation)
        guard let quick = appState.liveEngine.quickInspect(
            atAXPoint: axPoint,
            parentOffset: appState.parentOffset,
            siblingOffset: appState.siblingOffset,
            scaleFactor: scale
        ) else {
            return
        }

        // If hovering the exact same element we already enriched, keep enriched data!
        if !force, quick.id == lastElementID, appState.hoveredElement?.id == quick.id {
            return
        }

        lastElementID = quick.id

        // Instant 0ms cache hit if we already enriched this exact element in the current session!
        if let cached = enrichedCache[quick.id] {
            appState.hoveredElement = cached
            return
        }

        appState.hoveredElement = quick

        // Debounced 2-phase background pixel enrichment:
        // Phase 1 (~15ms): colors, contrast, border, corner radius stream immediately to HUD.
        // Phase 2 (~250ms): the app's own answer if available, otherwise font matching.
        // Let the pinned element's read finish, or its card would stay half filled in.
        if enrichTaskElementID == nil || enrichTaskElementID != appState.pinnedElement?.id {
            enrichTask?.cancel()
        }
        let targetID = quick.id
        enrichTaskElementID = targetID
        let engine = appState.liveEngine
        let strict = appState.strictAppFonts
        let useElectronInspector = appState.useElectronInspector
        let stateRef = appState
        enrichTask = Task.detached(priority: .userInitiated) { [weak self] in
            try? await Task.sleep(for: .milliseconds(30))
            guard !Task.isCancelled else { return }

            await MainActor.run { _ = stateRef.enrichingElementIDs.insert(targetID) }
            let enriched = await engine.enrichWithPixels(
                element: quick,
                runDeepFontMatch: true,
                strictAppFonts: strict,
                fastMode: true,
                useElectronInspector: useElectronInspector,
                cursorAXPoint: axPoint,
                onSurfaceReady: { surfaceOnly in
                    Task { @MainActor in
                        if stateRef.hoveredElement?.id == targetID {
                            stateRef.hoveredElement = surfaceOnly
                        }
                        if stateRef.pinnedElement?.id == targetID {
                            stateRef.pinnedElement = surfaceOnly
                        }
                    }
                }
            )
            await MainActor.run { _ = stateRef.enrichingElementIDs.remove(targetID) }
            guard !Task.isCancelled else { return }

            await MainActor.run { [weak self] in
                if let self {
                    if self.enrichedCache.count > 80 {
                        self.enrichedCache.removeAll()
                    }
                    self.enrichedCache[targetID] = enriched
                }
                if stateRef.hoveredElement?.id == targetID {
                    stateRef.hoveredElement = enriched
                }
                if stateRef.pinnedElement?.id == targetID {
                    stateRef.pinnedElement = enriched
                }
            }
        }
    }

    private func backingScale(atCocoaPoint pt: CGPoint) -> Double {
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(pt) }) {
            return Double(screen.backingScaleFactor)
        }
        return Double(NSScreen.main?.backingScaleFactor ?? 2.0)
    }
}
