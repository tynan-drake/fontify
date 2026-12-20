import SwiftUI
import AppKit
import UniformTypeIdentifiers
import FontifyCore

@MainActor
@Observable
final class AppState {
    // Preferences
    var preferredUnit: MeasurementUnit = .pt
    var colorFormat: ColorFormat = .hex
    var strictAppFonts: Bool = true

    /// Off by default: it opens a debugging port in the inspected app. See `ElectronFontInspector`.
    var useElectronInspector: Bool = UserDefaults.standard.bool(forKey: "useElectronInspector") {
        didSet {
            UserDefaults.standard.set(useElectronInspector, forKey: "useElectronInspector")
            if !useElectronInspector { Task { await ElectronFontInspector.shared.close() } }
        }
    }

    // Permissions
    var permissions: PermissionStatus = PermissionsManager.currentStatus()

    // Live Inspection State
    var isLiveInspecting: Bool = false
    var isPassThroughActive: Bool = false {
        didSet { pinnedCardController?.setHidden(isPassThroughActive) }
    }
    var hoveredElement: InspectedElement?
    var pinnedElement: InspectedElement?
    var cursorAXPoint: CGPoint = .zero
    var parentOffset: Int = 0
    var siblingOffset: Int = 0
    /// Elements whose colors and fonts are still being read. The pinned and hovered elements can overlap.
    var enrichingElementIDs: Set<String> = []
    /// Where the pinned card is, in AX coordinates, so the hover card can avoid it.
    var pinnedCardAXFrame: CGRect?

    // Screenshot Inspector State
    var screenshotDoc: ScreenshotDocument?
    var isAnalyzingScreenshot: Bool = false
    var selectedScreenshotElement: InspectedElement?
    var hoveredScreenshotElement: InspectedElement?
    var screenshotScaleOverride: Double? = nil
    var selectedScreenshotAppPath: String? = nil
    var statusMessage: String?

    var selectedScreenshotAppProfile: AppBundleFontProfile? {
        guard let path = selectedScreenshotAppPath else { return nil }
        return AppBundleInspector.shared.inspectAppBundle(at: URL(fileURLWithPath: path))
    }

    var availableAppsWithBundledFonts: [AppBundleFontProfile] {
        AppBundleInspector.shared.knownAppsWithBundledFonts()
    }

    // Services
    let liveEngine = LiveInspectionEngine()
    let screenshotAnalyzer = ScreenshotAnalyzer()
    private let hotKeyManager = GlobalHotKeyManager()

    private var liveController: LiveOverlayController?
    private var screenshotWindowController: ScreenshotWindowController?
    private var pinnedCardController: PinnedCardController?

    init() {
        refreshPermissions()
        hotKeyManager.register { [weak self] in
            Task { @MainActor [weak self] in
                self?.toggleLiveInspection()
            }
        }
    }

    func refreshPermissions() {
        permissions = PermissionsManager.currentStatus()
    }

    // MARK: - Live Inspection

    func toggleLiveInspection() {
        if isLiveInspecting {
            stopLiveInspection()
        } else {
            startLiveInspection()
        }
    }

    func startLiveInspection() {
        refreshPermissions()
        if !permissions.accessibilityGranted {
            PermissionsManager.requestAccessibilityPrompt()
            showToast("Grant Accessibility permission in System Settings, then try again.")
            return
        }
        if !permissions.screenRecordingGranted {
            PermissionsManager.requestScreenRecordingPrompt()
        }

        if liveController == nil {
            liveController = LiveOverlayController(appState: self)
        }
        pinnedElement = nil
        hoveredElement = nil
        parentOffset = 0
        siblingOffset = 0
        isPassThroughActive = false
        isLiveInspecting = true
        liveController?.start()
    }

    func stopLiveInspection() {
        isLiveInspecting = false
        isPassThroughActive = false
        liveController?.stop()
        clearPinnedElement()
        hoveredElement = nil
        parentOffset = 0
        siblingOffset = 0
        Task { await ElectronFontInspector.shared.close() }
    }

    /// Pins the hovered element, replacing any earlier pin. Unpins if it is already the pinned one.
    func togglePinForHoveredElement() {
        if let hovered = hoveredElement, hovered.id != pinnedElement?.id {
            pinnedElement = hovered
            showPinnedCard()
        } else {
            clearPinnedElement()
        }
    }

    func clearPinnedElement() {
        pinnedElement = nil
        pinnedCardController?.close()
    }

    private func showPinnedCard() {
        if pinnedCardController == nil {
            pinnedCardController = PinnedCardController(appState: self)
        }
        pinnedCardController?.show()
    }

    // MARK: - Freeze & Screenshot Capture

    func freezeCurrentScreen() {
        let point = cursorAXPoint
        let wasInspecting = isLiveInspecting
        if wasInspecting {
            stopLiveInspection()
        }

        refreshPermissions()
        guard permissions.screenRecordingGranted else {
            PermissionsManager.requestScreenRecordingPrompt()
            showToast("Grant Screen Recording permission to freeze the screen.")
            return
        }

        isAnalyzingScreenshot = true
        openScreenshotInspectorWindow()

        Task {
            // Brief yield so overlay windows fully dismiss before capture
            try? await Task.sleep(for: .milliseconds(120))
            do {
                if let captured = try await liveEngine.screenSampler.captureDisplay(containingAXPoint: point == .zero ? nil : point) {
                    let doc = await screenshotAnalyzer.analyzeScreenshot(
                        image: captured.image,
                        name: "Live Freeze \(formattedTime())",
                        scaleFactor: captured.scaleFactor
                    )
                    self.applyScreenshotDocument(doc)
                } else {
                    self.isAnalyzingScreenshot = false
                    self.showToast("Could not capture display. Check Screen Recording permission.")
                }
            } catch {
                self.isAnalyzingScreenshot = false
                self.showToast("Capture failed: \(error.localizedDescription)")
            }
        }
    }

    func captureInteractiveRegion() {
        if isLiveInspecting {
            stopLiveInspection()
        }

        Task {
            let captured = await Self.runInteractiveScreenCapture()
            switch captured {
            case .success(let cgImg):
                if let cgImg {
                    loadScreenshotImage(cgImg, name: "Region Capture \(formattedTime())")
                }
            case .failure:
                showToast("Failed to launch macOS screen capture.")
            }
        }
    }

    private nonisolated static func runInteractiveScreenCapture() async -> Result<CGImage?, Error> {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("fontify-capture-\(UUID().uuidString).png")

                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                process.arguments = ["-i", "-o", tempURL.path]

                do {
                    try process.run()
                    process.waitUntilExit()
                } catch {
                    continuation.resume(returning: .failure(error))
                    return
                }

                defer { try? FileManager.default.removeItem(at: tempURL) }

                guard process.terminationStatus == 0,
                      FileManager.default.fileExists(atPath: tempURL.path),
                      let nsImg = NSImage(contentsOf: tempURL),
                      let cgImg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                    continuation.resume(returning: .success(nil))
                    return
                }

                continuation.resume(returning: .success(cgImg))
            }
        }
    }

    func openScreenshotFilePicker() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .heic, .tiff, .webP, .bmp]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.title = "Open Desktop or Mobile Screenshot"

        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            loadScreenshotURL(url)
        }
    }

    func loadScreenshotURL(_ url: URL) {
        guard let nsImg = NSImage(contentsOf: url),
              let cgImg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            showToast("Could not read image from \(url.lastPathComponent).")
            return
        }
        loadScreenshotImage(cgImg, name: url.lastPathComponent)
    }

    func pasteScreenshotFromClipboard() {
        let pb = NSPasteboard.general
        if let nsImg = NSImage(pasteboard: pb),
           let cgImg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            loadScreenshotImage(cgImg, name: "Clipboard \(formattedTime())")
            return
        }
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let first = urls.first {
            loadScreenshotURL(first)
            return
        }
        showToast("No image found in clipboard.")
    }

    func loadScreenshotImage(_ image: CGImage, name: String, scaleOverride: Double? = nil) {
        openScreenshotInspectorWindow()
        isAnalyzingScreenshot = true
        selectedScreenshotElement = nil
        hoveredScreenshotElement = nil

        Task {
            let doc = await screenshotAnalyzer.analyzeScreenshot(
                image: image,
                name: name,
                scaleFactor: scaleOverride
            )
            self.applyScreenshotDocument(doc)
        }
    }

    func updateScreenshotScale(_ newScale: Double) {
        guard let doc = screenshotDoc, abs(doc.scaleFactor - newScale) > 0.01 else { return }
        screenshotScaleOverride = newScale
        loadScreenshotImage(doc.image, name: doc.name, scaleOverride: newScale)
    }

    func selectScreenshotElement(_ element: InspectedElement, forceRematch: Bool = false) {
        selectedScreenshotElement = element
        guard let doc = screenshotDoc else { return }

        if forceRematch || (element.typography?.topMatches.isEmpty ?? true) {
            let analyzer = screenshotAnalyzer
            let img = doc.image
            let scale = doc.scaleFactor
            let elemID = element.id
            let appProfile = selectedScreenshotAppProfile
            let strict = strictAppFonts

            Task.detached(priority: .userInitiated) { [weak self] in
                let enriched = analyzer.runDeepFontMatch(
                    for: element,
                    in: img,
                    scaleFactor: scale,
                    appBundleProfile: appProfile,
                    strictAppFonts: strict
                )
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    if self.selectedScreenshotElement?.id == elemID {
                        self.selectedScreenshotElement = enriched
                    }
                    if let currentDoc = self.screenshotDoc {
                        let updatedList = currentDoc.elements.map { $0.id == elemID ? enriched : $0 }
                        self.screenshotDoc = ScreenshotDocument(
                            id: currentDoc.id,
                            name: currentDoc.name,
                            image: currentDoc.image,
                            scaleFactor: currentDoc.scaleFactor,
                            elements: updatedList,
                            createdAt: currentDoc.createdAt
                        )
                    }
                }
            }
        }
    }

    func updateScreenshotAppContext(_ bundlePath: String?) {
        selectedScreenshotAppPath = bundlePath
        if let selected = selectedScreenshotElement {
            selectScreenshotElement(selected, forceRematch: true)
        }
    }

    func analyzeCustomMarquee(rectPt: CGRect) {
        guard let doc = screenshotDoc else { return }
        let analyzer = screenshotAnalyzer
        let img = doc.image
        let scale = doc.scaleFactor
        let appProfile = selectedScreenshotAppProfile
        let strict = strictAppFonts

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let custom = analyzer.analyzeCustomSelection(
                rectPt: rectPt,
                in: img,
                scaleFactor: scale,
                appBundleProfile: appProfile,
                strictAppFonts: strict
            ) else {
                return
            }
            await MainActor.run { [weak self] in
                self?.selectedScreenshotElement = custom
            }
        }
    }

    func openScreenshotInspectorWindow() {
        if screenshotWindowController == nil {
            screenshotWindowController = ScreenshotWindowController(appState: self)
        }
        screenshotWindowController?.show()
    }

    private func applyScreenshotDocument(_ doc: ScreenshotDocument) {
        screenshotDoc = doc
        screenshotScaleOverride = doc.scaleFactor
        selectedScreenshotElement = doc.elements.first
        isAnalyzingScreenshot = false
        if let first = doc.elements.first {
            selectScreenshotElement(first)
        }
    }

    // MARK: - Clipboard & Toast

    func copyToClipboard(_ value: String, label: String = "Copied") {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(value, forType: .string)
        showToast("\(label): \(value)")
    }

    /// Copies what the app under the cursor exposes about its fonts. Waits a few seconds first,
    /// because the cursor is over Fontify's own menu when this is clicked.
    func copyTextMarkerDiagnostics() {
        showToast("Point at some text. Reading it in 3 seconds…")
        Task {
            try? await Task.sleep(for: .seconds(3))
            let axPoint = AccessibilityInspector.cocoaToAXPoint(NSEvent.mouseLocation)
            let report = liveEngine.axInspector.textMarkerDiagnostics(atAXPoint: axPoint)
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(report, forType: .string)
            NSSound(named: "Pop")?.play()
            showToast("Font diagnostics copied")
        }
    }

    func showToast(_ message: String) {
        statusMessage = message
        Task {
            try? await Task.sleep(for: .seconds(2.4))
            if statusMessage == message {
                statusMessage = nil
            }
        }
    }

    private func formattedTime() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: Date())
    }
}
