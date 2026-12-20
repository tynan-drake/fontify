import SwiftUI
import AppKit
import UniformTypeIdentifiers
import FontifyCore

@MainActor
final class ScreenshotWindowController {
    private unowned let appState: AppState
    private var window: NSWindow?

    init(appState: AppState) {
        self.appState = appState
    }

    func show() {
        if window == nil {
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1120, height: 740),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            win.title = "Fontify · Screenshot & Mobile Inspector"
            win.minSize = NSSize(width: 780, height: 520)
            win.isReleasedWhenClosed = false
            win.center()
            win.contentView = NSHostingView(rootView: ScreenshotInspectorView(appState: appState))
            window = win
        }

        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

enum ScreenshotTool: String, CaseIterable, Identifiable {
    case inspect = "Inspect"
    case marquee = "Marquee"
    var id: String { rawValue }
}

struct ScreenshotInspectorView: View {
    @Bindable var appState: AppState
    @State private var tool: ScreenshotTool = .inspect
    @State private var zoom: CGFloat = 1.0
    @State private var showAllBoxes: Bool = false
    @State private var marqueeStartPt: CGPoint?
    @State private var marqueeCurrentPt: CGPoint?
    @State private var isDropTargeted: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            if !appState.permissions.allGranted {
                permissionsBanner
                    .task {
                        while !Task.isCancelled && !appState.permissions.allGranted {
                            try? await Task.sleep(for: .seconds(1.5))
                            appState.refreshPermissions()
                        }
                    }
            }
            Divider()
            HSplitView {
                canvasPane
                    .frame(minWidth: 480, maxWidth: .infinity, maxHeight: .infinity)

                InspectorDetailView(
                    element: appState.selectedScreenshotElement ?? appState.hoveredScreenshotElement,
                    unit: appState.preferredUnit,
                    colorFormat: appState.colorFormat,
                    onCopy: { val, label in appState.copyToClipboard(val, label: label) }
                )
                .frame(minWidth: 280, idealWidth: 315, maxWidth: 380)
            }
            if let status = appState.statusMessage {
                HStack {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(status)
                        .font(.caption)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color(nsColor: .controlBackgroundColor))
            }
        }
        .onDrop(of: [.fileURL, .image], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
    }

    private var permissionsBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.shield")
                .foregroundStyle(.orange)
            Text("Permissions needed for live hover & screen capture:")
                .font(.caption.weight(.medium))

            if !appState.permissions.accessibilityGranted {
                Button("Grant Accessibility") {
                    PermissionsManager.requestAccessibilityPrompt()
                    PermissionsManager.openAccessibilitySettings()
                }
                .controlSize(.small)
            }

            if !appState.permissions.screenRecordingGranted {
                Button("Grant Screen Recording") {
                    PermissionsManager.requestScreenRecordingPrompt()
                    PermissionsManager.openScreenRecordingSettings()
                }
                .controlSize(.small)
            }

            Spacer()

            Button("Refresh") {
                appState.refreshPermissions()
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.12))
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        HStack(spacing: 10) {
            Button {
                appState.toggleLiveInspection()
            } label: {
                Label(
                    appState.isLiveInspecting ? "Stop Live" : "Inspect Live (\(GlobalHotKeyManager.defaultShortcutLabel))",
                    systemImage: appState.isLiveInspecting ? "stop.circle.fill" : "cursorarrow.rays"
                )
            }
            .buttonStyle(.borderedProminent)
            .tint(appState.isLiveInspecting ? .red : .accentColor)

            Divider().frame(height: 18)

            Button {
                appState.captureInteractiveRegion()
            } label: {
                Label("Capture", systemImage: "viewfinder")
            }

            Button {
                appState.openScreenshotFilePicker()
            } label: {
                Label("Open", systemImage: "folder")
            }

            Button {
                appState.pasteScreenshotFromClipboard()
            } label: {
                Label("Paste", systemImage: "doc.on.clipboard")
            }
            .keyboardShortcut("v", modifiers: .command)

            Divider().frame(height: 18)

            Picker("Tool", selection: $tool) {
                Label("Inspect", systemImage: "cursorarrow").tag(ScreenshotTool.inspect)
                Label("Marquee", systemImage: "rectangle.dashed").tag(ScreenshotTool.marquee)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 170)

            Toggle("Boxes", isOn: $showAllBoxes)
                .toggleStyle(.checkbox)
                .controlSize(.small)

            Spacer()

            if let doc = appState.screenshotDoc {
                // Optional App Bundle font context picker (e.g. Ableton Live 13 Beta)
                let apps = appState.availableAppsWithBundledFonts
                if !apps.isEmpty {
                    Picker("App Fonts", selection: Binding(
                        get: { appState.selectedScreenshotAppPath ?? "" },
                        set: { appState.updateScreenshotAppContext($0.isEmpty ? nil : $0) }
                    )) {
                        Text("All Fonts").tag("")
                        Divider()
                        ForEach(apps, id: \.bundlePath) { app in
                            Text(app.appName).tag(app.bundlePath)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(maxWidth: 150)
                    .help("Prioritize fonts bundled inside a specific installed app")
                }

                // Display scale selector (crucial for @3x mobile screenshots vs @2x Mac Retina)
                HStack(spacing: 4) {
                    Text("Scale:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("Scale", selection: Binding(
                        get: { doc.scaleFactor },
                        set: { appState.updateScreenshotScale($0) }
                    )) {
                        Text("1x").tag(1.0)
                        Text("2x").tag(2.0)
                        Text("3x").tag(3.0)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 108)
                }
            }

            Picker("Unit", selection: $appState.preferredUnit) {
                ForEach(MeasurementUnit.allCases) { u in
                    Text(u.label).tag(u)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 72)

            Picker("Color", selection: $appState.colorFormat) {
                ForEach(ColorFormat.allCases) { fmt in
                    Text(fmt.rawValue).tag(fmt)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .frame(width: 72)

            HStack(spacing: 4) {
                Button { zoom = max(0.25, zoom - 0.25) } label: { Image(systemName: "minus.magnifyingglass") }
                Text("\(Int((zoom * 100).rounded()))%")
                    .font(.system(size: 11, design: .monospaced))
                    .frame(width: 40)
                Button { zoom = min(4.0, zoom + 0.25) } label: { Image(systemName: "plus.magnifyingglass") }
                Button("100%") { zoom = 1.0 }
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Interactive Canvas

    private var canvasPane: some View {
        ZStack {
            Color(nsColor: .underPageBackgroundColor)

            if appState.isAnalyzingScreenshot {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Detecting text, UI blocks, colors & spacing…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else if let doc = appState.screenshotDoc {
                ScrollView([.horizontal, .vertical]) {
                    let displaySize = CGSize(
                        width: doc.sizePt.width * zoom,
                        height: doc.sizePt.height * zoom
                    )

                    ZStack(alignment: .topLeading) {
                        Image(decorative: doc.image, scale: doc.scaleFactor)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: displaySize.width, height: displaySize.height)

                        Canvas { ctx, _ in
                            drawScreenshotOverlays(ctx: &ctx, doc: doc)
                        }
                        .frame(width: displaySize.width, height: displaySize.height)
                        .allowsHitTesting(false)
                    }
                    .frame(width: displaySize.width, height: displaySize.height)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        guard tool == .inspect else { return }
                        switch phase {
                        case .active(let loc):
                            let pt = CGPoint(x: loc.x / zoom, y: loc.y / zoom)
                            appState.hoveredScreenshotElement = hitTestElement(atPt: pt, in: doc)
                        case .ended:
                            appState.hoveredScreenshotElement = nil
                        }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                if tool == .marquee {
                                    marqueeStartPt = CGPoint(x: value.startLocation.x / zoom, y: value.startLocation.y / zoom)
                                    marqueeCurrentPt = CGPoint(x: value.location.x / zoom, y: value.location.y / zoom)
                                }
                            }
                            .onEnded { value in
                                if tool == .marquee {
                                    let p0 = CGPoint(x: value.startLocation.x / zoom, y: value.startLocation.y / zoom)
                                    let p1 = CGPoint(x: value.location.x / zoom, y: value.location.y / zoom)
                                    let rect = CGRect(
                                        x: min(p0.x, p1.x),
                                        y: min(p0.y, p1.y),
                                        width: abs(p1.x - p0.x),
                                        height: abs(p1.y - p0.y)
                                    )
                                    marqueeStartPt = nil
                                    marqueeCurrentPt = nil
                                    if rect.width >= 4 && rect.height >= 4 {
                                        appState.analyzeCustomMarquee(rectPt: rect)
                                    }
                                } else {
                                    let pt = CGPoint(x: value.location.x / zoom, y: value.location.y / zoom)
                                    if let hit = hitTestElement(atPt: pt, in: doc) {
                                        appState.selectScreenshotElement(hit)
                                    }
                                }
                            }
                    )
                    .padding(32)
                }
            } else {
                emptyDropZone
            }

            if isDropTargeted {
                RoundedRectangle(cornerRadius: 14)
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                    .background(Color.accentColor.opacity(0.08))
                    .padding(16)
            }
        }
    }

    private var emptyDropZone: some View {
        VStack(spacing: 14) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text("Drop any macOS or Mobile Screenshot here")
                .font(.title3.weight(.semibold))
            Text("Supports PNG, JPG, HEIC, or paste from clipboard (⌘V).\nAuto-detects @3x iPhone/Android and @2x Retina macOS scale.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button("Capture Region") { appState.captureInteractiveRegion() }
                    .buttonStyle(.borderedProminent)
                Button("Open Image…") { appState.openScreenshotFilePicker() }
                Button("Paste (⌘V)") { appState.pasteScreenshotFromClipboard() }
            }
        }
        .padding(40)
    }

    private func hitTestElement(atPt pt: CGPoint, in doc: ScreenshotDocument) -> InspectedElement? {
        // Elements are already sorted smallest-area first, so deepest/tightest element wins!
        doc.elements.first { $0.frame.contains(pt) }
    }

    private func drawScreenshotOverlays(ctx: inout GraphicsContext, doc: ScreenshotDocument) {
        let z = zoom

        // 1. Optional faint outlines for all detected elements
        if showAllBoxes {
            for el in doc.elements {
                let r = scaled(el.frame, by: z)
                ctx.stroke(Path(r), with: .color(Color.cyan.opacity(0.35)), lineWidth: 1)
            }
        }

        // 2. Selected element (solid purple/blue)
        if let sel = appState.selectedScreenshotElement {
            let r = scaled(sel.frame, by: z)
            ctx.fill(Path(r), with: .color(Color.purple.opacity(0.10)))
            ctx.stroke(Path(r), with: .color(Color.purple), lineWidth: 2)
        }

        // 3. Hovered element (blue)
        if let hov = appState.hoveredScreenshotElement {
            let r = scaled(hov.frame, by: z)
            ctx.fill(Path(r), with: .color(Color.accentColor.opacity(0.09)))
            ctx.stroke(Path(r), with: .color(Color(red: 0.04, green: 0.52, blue: 1.0)), lineWidth: 1.5)
        }

        // 4. Figma-style spacing redlines:
        //    If both selected & hovered differ -> show distances between them!
        //    Else show spacing guides for hovered or selected element to its parent container.
        let guides: [SpacingGuide]
        if let sel = appState.selectedScreenshotElement,
           let hov = appState.hoveredScreenshotElement,
           sel.id != hov.id {
            guides = SpacingInfo.guidesBetween(source: sel.frame, target: hov.frame)
        } else {
            guides = (appState.hoveredScreenshotElement ?? appState.selectedScreenshotElement)?.spacing?.guides ?? []
        }

        for g in guides {
            let s = CGPoint(x: g.start.x * z, y: g.start.y * z)
            let e = CGPoint(x: g.end.x * z, y: g.end.y * z)
            var p = Path()
            p.move(to: s)
            p.addLine(to: e)
            ctx.stroke(p, with: .color(Color.red), lineWidth: 1.25)

            let label = appState.preferredUnit.format(g.distancePt, scale: doc.scaleFactor)
            let mid = CGPoint(x: (s.x + e.x) / 2, y: (s.y + e.y) / 2)
            let resolved = ctx.resolve(
                Text(label)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)
            )
            let sz = resolved.measure(in: CGSize(width: 120, height: 24))
            let pill = CGRect(x: mid.x - sz.width / 2 - 4, y: mid.y - sz.height / 2 - 2, width: sz.width + 8, height: sz.height + 4)
            ctx.fill(Path(roundedRect: pill, cornerRadius: 4), with: .color(Color.red))
            ctx.draw(resolved, at: mid, anchor: .center)
        }

        // 5. Active marquee drag box
        if let s = marqueeStartPt, let c = marqueeCurrentPt {
            let r = CGRect(
                x: min(s.x, c.x) * z,
                y: min(s.y, c.y) * z,
                width: abs(c.x - s.x) * z,
                height: abs(c.y - s.y) * z
            )
            ctx.fill(Path(r), with: .color(Color.orange.opacity(0.14)))
            ctx.stroke(Path(r), with: .color(Color.orange), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
        }
    }

    private func scaled(_ rect: CGRect, by z: CGFloat) -> CGRect {
        CGRect(x: rect.minX * z, y: rect.minY * z, width: rect.width * z, height: rect.height * z)
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                        Task { @MainActor in appState.loadScreenshotURL(url) }
                    } else if let url = item as? URL {
                        Task { @MainActor in appState.loadScreenshotURL(url) }
                    }
                }
                return true
            }
            if provider.canLoadObject(ofClass: NSImage.self) {
                _ = provider.loadObject(ofClass: NSImage.self) { obj, _ in
                    if let nsImg = obj as? NSImage,
                       let cgImg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                        Task { @MainActor in appState.loadScreenshotImage(cgImg, name: "Dropped Image") }
                    }
                }
                return true
            }
        }
        return false
    }
}
