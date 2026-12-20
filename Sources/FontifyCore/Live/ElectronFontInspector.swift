import Foundation
import AppKit
import Darwin
import os

/// Reads the exact rendered font from an Electron app by asking its own browser engine.
///
/// Electron apps built with the `nodeCliInspect` fuse on open a Node inspector on localhost when
/// sent `SIGUSR1`. From there the app's main process can run the same DevTools query Chrome's
/// "Rendered Fonts" panel uses. Nothing is written to the app or its page.
///
/// The port is reachable by any program on this Mac while open, so this is opt-in, and a timer set
/// inside the app closes the port after a few idle seconds even if Fontify quits or crashes.
public actor ElectronFontInspector {
    public static let shared = ElectronFontInspector()

    private static let log = Logger(subsystem: "com.fontify.inspector", category: "ElectronFontInspector")
    private static let port = 9229
    private static let idleCloseMs = 5000

    private struct Session {
        let pid: pid_t
        let socket: URLSessionWebSocketTask
        /// The port was already open, so someone else is debugging this app. Leave it open.
        let wasAlreadyOpen: Bool
    }

    private var session: Session?
    private var nextMessageID = 0
    private var failedPIDs: Set<pid_t> = []

    public init() {}

    // MARK: - Public

    /// Whether the app at `bundleURL` allows this, judged from its build settings alone.
    public nonisolated static func isSupported(bundleURL: URL) -> Bool {
        if let cached = supportCache.withLock({ $0[bundleURL.path] }) { return cached }
        let binary = bundleURL.appendingPathComponent(
            "Contents/Frameworks/Electron Framework.framework/Electron Framework"
        )
        let supported = (try? Data(contentsOf: binary, options: .alwaysMapped)).map(inspectFuseIsOn) ?? false
        supportCache.withLock { $0[bundleURL.path] = supported }
        return supported
    }

    /// Exact typography for the text at `point` (screen points, top-left origin).
    ///
    /// Returns `nil` whenever the answer is not certain, including when the text found there does
    /// not match `expectedText` from Accessibility.
    public func typography(pid: pid_t, bundleURL: URL, at point: CGPoint, expectedText: String?) async -> TypographyInfo? {
        guard !failedPIDs.contains(pid), Self.isSupported(bundleURL: bundleURL) else { return nil }
        // An open session may have been closed by the idle timer, so allow one reconnect.
        for _ in 0..<2 {
            let reusing = session?.pid == pid
            do {
                let session = try await connect(to: pid)
                let expression = Self.script(
                    x: point.x, y: point.y, closeAfterMs: session.wasAlreadyOpen ? nil : Self.idleCloseMs
                )
                guard let json = try await evaluate(expression, in: session) else { return nil }
                return Self.typography(fromJSON: json, expectedText: expectedText)
            } catch {
                drop()
                if Task.isCancelled { return nil }
                if reusing { continue }
                Self.log.notice("Inspector unavailable for pid \(pid): \(String(describing: error), privacy: .public)")
                failedPIDs.insert(pid)
                return nil
            }
        }
        return nil
    }

    /// Closes the port now instead of waiting for the idle timer.
    public func close() async {
        guard let session else { return }
        if !session.wasAlreadyOpen {
            _ = try? await evaluate("globalThis.__fontifyClose?.(); ''", in: session)
        }
        drop()
    }

    // MARK: - Safety checks

    private static let supportCache = OSAllocatedUnfairLock<[String: Bool]>(initialState: [:])

    /// Electron stores its build-time switches after a fixed marker: version, count, then one
    /// character per fuse. The fourth is `EnableNodeCliInspectArguments`. Universal binaries carry
    /// one copy per architecture, and all must agree.
    static func inspectFuseIsOn(in binary: Data) -> Bool {
        let marker = Data("dL7pKGdnNz796PbbjQWNKmHXBZaB9tsX".utf8)
        var found = false
        var searchStart = binary.startIndex
        while let range = binary.range(of: marker, in: searchStart..<binary.endIndex) {
            let version = range.upperBound, count = version + 1, fuse = version + 2 + 3
            guard fuse < binary.endIndex, binary[version] == 1, binary[count] >= 4,
                  binary[fuse] == UInt8(ascii: "1") else { return false }
            found = true
            searchStart = range.upperBound
        }
        return found
    }

    /// `SIGUSR1` terminates a process that has no handler for it, so check for one first.
    static func handlesInspectSignal(_ pid: pid_t) -> Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return false }
        return (UInt32(bitPattern: Int32(truncatingIfNeeded: info.kp_proc.p_sigcatch)) >> UInt32(SIGUSR1 - 1)) & 1 == 1
    }

    private enum PortOwner { case target, other, nobody }

    /// Another debugger may hold the port. Never talk to a process other than the one inspected.
    private static func portOwner(target: pid_t) -> PortOwner {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fp"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return .other }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let pids = String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line in
            line.hasPrefix("p") ? pid_t(line.dropFirst()) : nil
        }
        if pids.isEmpty { return .nobody }
        return pids.allSatisfy { $0 == target } ? .target : .other
    }

    // MARK: - Connection

    private enum InspectorError: Error {
        case signalNotHandled, portInUse, didNotOpen, badResponse
    }

    private func connect(to pid: pid_t) async throws -> Session {
        if let session, session.pid == pid, session.socket.closeCode == .invalid { return session }
        await close()

        let owner = Self.portOwner(target: pid)
        guard owner != .other else { throw InspectorError.portInUse }
        if owner == .nobody {
            guard Self.handlesInspectSignal(pid) else { throw InspectorError.signalNotHandled }
            kill(pid, SIGUSR1)
        }

        struct Target: Decodable { let webSocketDebuggerUrl: URL }
        let list = URL(string: "http://127.0.0.1:\(Self.port)/json/list")!
        for _ in 0..<40 {
            try Task.checkCancellation()
            if let (data, _) = try? await URLSession.shared.data(from: list),
               let url = (try? JSONDecoder().decode([Target].self, from: data))?.first?.webSocketDebuggerUrl {
                guard Self.portOwner(target: pid) == .target else { throw InspectorError.portInUse }
                let socket = URLSession.shared.webSocketTask(with: url)
                socket.maximumMessageSize = 4 << 20
                socket.resume()
                let opened = Session(pid: pid, socket: socket, wasAlreadyOpen: owner == .target)
                session = opened
                return opened
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw InspectorError.didNotOpen
    }

    private func drop() {
        session?.socket.cancel(with: .normalClosure, reason: nil)
        session = nil
    }

    private func evaluate(_ expression: String, in session: Session) async throws -> String? {
        nextMessageID += 1
        let id = nextMessageID
        let message: [String: Any] = [
            "id": id, "method": "Runtime.evaluate",
            "params": [
                "expression": expression, "awaitPromise": true,
                "returnByValue": true, "includeCommandLineAPI": true
            ]
        ]
        let payload = try JSONSerialization.data(withJSONObject: message)
        let socket = session.socket

        // A busy app must not hang the hover, so give up by closing the socket.
        let timeout = Task {
            try await Task.sleep(for: .seconds(2))
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer { timeout.cancel() }

        try await socket.send(.string(String(decoding: payload, as: UTF8.self)))
        while true {
            guard case .string(let text) = try await socket.receive(),
                  let reply = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
                throw InspectorError.badResponse
            }
            guard reply["id"] as? Int == id else { continue }
            let result = (reply["result"] as? [String: Any])?["result"] as? [String: Any]
            return result?["value"] as? String
        }
    }

    // MARK: - The query

    /// Runs in the app's main process. Finds the web page under the point, asks DevTools which font
    /// drew the text there, and returns JSON ('' when there is no certain answer).
    static func script(x: Double, y: Double, closeAfterMs: Int?) -> String {
        let timer = closeAfterMs.map { ms in
            """
            globalThis.__fontifyClose = () => {
              clearTimeout(globalThis.__fontifyTimer);
              setTimeout(() => load('inspector').close(), 20);
            };
            clearTimeout(globalThis.__fontifyTimer);
            globalThis.__fontifyTimer = setTimeout(globalThis.__fontifyClose, \(ms));
            """
        } ?? ""
        return """
        (async () => {
          const load = typeof require === 'function' ? require : process.mainModule.require;
          \(timer)
          const { BrowserWindow } = load('electron');
          const px = \(x), py = \(y);
          const inside = b => px >= b.x && py >= b.y && px < b.x + b.width && py < b.y + b.height;
          const hits = [];
          for (const win of BrowserWindow.getAllWindows()) {
            if (win.isDestroyed() || !win.isVisible() || win.isMinimized()) continue;
            const c = win.getContentBounds();
            if (!inside(c)) continue;
            const found = [{ wc: win.webContents, x: px - c.x, y: py - c.y }];
            const visit = (view, ox, oy) => {
              for (const child of view.children ?? []) {
                const b = child.getBounds();
                const box = { x: ox + b.x, y: oy + b.y, width: b.width, height: b.height };
                if (child.getVisible?.() === false || !inside(box)) continue;
                if (child.webContents && child.webContents !== win.webContents)
                  found.push({ wc: child.webContents, x: px - box.x, y: py - box.y });
                visit(child, box.x, box.y);
              }
            };
            if (win.contentView) visit(win.contentView, c.x, c.y);
            hits.push({ focused: win.isFocused(), page: found[found.length - 1] });
          }
          hits.sort((a, b) => b.focused - a.focused);
          for (const { page } of hits) {
            const { wc } = page;
            if (!wc || wc.isDestroyed() || wc.debugger.isAttached()) continue;
            const d = wc.debugger;
            try { d.attach('1.3'); } catch { continue; }
            try {
              const zoom = wc.getZoomFactor();
              await d.sendCommand('DOM.enable');
              await d.sendCommand('CSS.enable');
              await d.sendCommand('DOM.getDocument', { depth: 0 });
              const at = await d.sendCommand('DOM.getNodeForLocation', {
                x: Math.round(page.x / zoom), y: Math.round(page.y / zoom), ignorePointerEventsNone: true });
              const { nodeIds } = await d.sendCommand('DOM.pushNodesByBackendIdsToFrontend',
                { backendNodeIds: [at.backendNodeId] });
              const { fonts } = await d.sendCommand('CSS.getPlatformFontsForNode', { nodeId: nodeIds[0] });
              if (!fonts.length) continue;
              fonts.sort((a, b) => b.glyphCount - a.glyphCount);
              const { object } = await d.sendCommand('DOM.resolveNode', { backendNodeId: at.backendNodeId });
              const css = await d.sendCommand('Runtime.callFunctionOn', {
                objectId: object.objectId, returnByValue: true, functionDeclaration: `function () {
                  const e = this.nodeType === 1 ? this : this.parentElement, s = getComputedStyle(e);
                  return { text: (this.value || this.textContent || '').slice(0, 2000), size: parseFloat(s.fontSize),
                    weight: parseFloat(s.fontWeight), italic: s.fontStyle !== 'normal',
                    tracking: parseFloat(s.letterSpacing) || 0, lineHeight: parseFloat(s.lineHeight) || null };
                }` });
              return JSON.stringify({ family: fonts[0].familyName, postScriptName: fonts[0].postScriptName,
                ...css.result.value });
            } catch { continue; } finally { try { d.detach(); } catch {} }
          }
          return '';
        })()
        """
    }

    private struct Answer: Decodable {
        let family: String
        let postScriptName: String?
        let text: String
        let size: Double
        let weight: Double?
        let italic: Bool
        let tracking: Double
        let lineHeight: Double?
    }

    static func typography(fromJSON json: String, expectedText: String?) -> TypographyInfo? {
        guard let answer = try? JSONDecoder().decode(Answer.self, from: Data(json.utf8)), answer.size > 0 else { return nil }
        func normalize(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
        let found = normalize(answer.text)
        if let expected = expectedText.map(normalize), !expected.isEmpty {
            // CSS text-transform and truncation change length, not order, so one contains the other.
            guard !found.isEmpty, found.contains(expected) || expected.contains(found) else { return nil }
        }

        let name = answer.postScriptName ?? ""
        let isSystem = name.hasPrefix(".") || answer.family.hasPrefix(".")
        // Chromium may report a face name ("Avenir Next Medium"); prefer the family proper.
        let family = isSystem
            ? AccessibilityInspector.displayFamily(forSystemName: name.isEmpty ? answer.family : name)
            : NSFont(name: name, size: 12).flatMap { $0.fontName == name ? $0.familyName : nil } ?? answer.family
        let lower = name.lowercased()
        return TypographyInfo(
            textSample: String(answer.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80)),
            fontFamily: family,
            postScriptName: name.isEmpty ? nil : name,
            sizePt: answer.size,
            weight: answer.weight.flatMap { FontWeightClass(rawValue: min(900, max(100, Int(($0 / 100).rounded()) * 100))) },
            lineHeightPt: answer.lineHeight,
            isItalic: answer.italic,
            isMonospace: lower.contains("mono") || lower.contains("menlo") || lower.contains("courier"),
            confidence: .exact,
            topMatches: [FontMatchCandidate(familyName: family, postScriptName: name.isEmpty ? family : name, similarity: 1)],
            letterSpacingEm: answer.tracking / answer.size
        )
    }
}
