# Fontify

A 100% local, native macOS menu bar inspector for macOS apps and desktop/mobile screenshots.

## Features

- **Menu Bar App (`LSUIElement`)**: Lives quietly in your macOS menu bar with a global toggle shortcut (`⌃⇧I`).
- **Live Hover Inspector**:
  - Uses macOS Accessibility (`AXUIElement`) for instant 60fps bounding boxes, parent/sibling spacing redlines, and **exact** `NSFont`/`NSColor` whenever exposed by native AppKit controls.
  - Uses `ScreenCaptureKit` (excluding Fontify's own overlays) for real-time pixel enrichment: dominant background & foreground colors, WCAG 2.1 contrast ratio & grade (`AAA`/`AA`/`AA Large`/`Fail`), border width/color, estimated corner radius, and local font matching (see [How fonts are identified](#how-fonts-are-identified)).
  - **Keyboard & Mouse Controls while inspecting**:
    - `P`: Pin the hover card in place next to its element. Click a row to copy its value. Press `P` again on the same element, or `Esc`, to unpin. Hover any second element to measure Figma-style distance between them.
    - `Click`: Blocked, so it never triggers buttons/maps in the app underneath.
    - `Hold Space`: Temporarily unfreeze clicks & hide the overlay so you can click, drag, pan, or open menus in the underlying app; release `Space` to immediately resume Live Inspect.
    - `[` / `]` (or `↑` / `↓`, or `⌥ + Scroll`): Step up/down the Accessibility parent/child tree.
    - `F`: Freeze the current screen directly into the Screenshot Inspector.
    - `Esc`: Unpin element or exit Live Inspect.
- **Screenshot & Mobile Inspector**:
  - Capture any region/window, freeze from Live mode, drag-and-drop PNG/JPG/HEIC images, or paste from clipboard (`⌘V`).
  - Auto-detects `@3x` mobile (iPhone/Android) and `@2x` macOS Retina scale factors, with an instant `1x / 2x / 3x` toggle.
  - Runs 100% offline Apple Vision text & UI block detection, surface analysis, spacing redlines, and Top-3 local font matching with live font previews.
  - Includes a **Marquee** tool to drag and inspect any custom pixel region.

## How fonts are identified

Fontify uses the first of these that gives an answer:

1. **Accessibility (exact).** Native AppKit and WebKit text reports its own font, size and colour.
2. **Electron inspector (exact, off by default).** Turn on "Exact Fonts in Electron Apps" in the menu to read the font from the app's own page. It works only in Electron apps that ship with Node's inspector allowed, such as VS Code and GitHub Desktop. While you hover, it opens the app's debugging port (`127.0.0.1:9229`), which other programs on your Mac could also connect to. It closes after 5 seconds without use.
3. **Pixel matching (estimate).** Draws the line of text in every installed font and compares the pixels. Chrome and other Electron apps report their font size but not its name, so the size comes from the app when it fits the pixels.

Pixel matching can only name fonts that are installed or that Fontify finds inside an app. For any other font it shows "No confident match" when nothing fits well, but a close lookalike can still be named. Labels cut off with "…" are the least reliable case.

`FontMatchBenchmark` measures pixel matching on 80 lines of text drawn by Chrome. To redraw them, run `node scripts/render-font-corpus.mjs`.

## Build & Run

```bash
# Run unit tests
swift test

# Build & package Fontify.app (debug or release)
./scripts/bundle.sh
# or: ./scripts/bundle.sh release

# Launch the menu bar app
open build/Fontify.app
```

## Permissions

On first launch, grant two macOS Privacy permissions from the Fontify menu bar popover (or **System Settings → Privacy & Security**):
1. **Accessibility** — required for Live Hover bounding boxes, spacing, and native typography.
2. **Screen Recording** — required for live pixel sampling (colors, borders, corner radii, font matching) and screen freeze.
