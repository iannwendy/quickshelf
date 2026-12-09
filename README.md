<p align="center">
  <img src="Resources/AppIcon.png" alt="QuickShelf App Icon" width="128" height="128">
</p>

<h1 align="center">QuickShelf v2.0.0</h1>

<p align="center">
  A Dropover-grade, 100% local &amp; offline macOS floating drag-and-drop shelf utility written from scratch in Swift 6 and AppKit.
</p>

<p align="center">
  <strong>Zero third-party dependencies</strong> · <strong>Zero network calls</strong> · <strong>Zero Accessibility / Input Monitoring TCC prompts</strong> · <strong>macOS 14.0+</strong>
</p>

---

## Visual Preview

<table>
  <tr>
    <td align="center" width="50%">
      <img src="docs/screenshots/compact-stack-dark.png" alt="Compact Shelf & 3-Card Desktop Stacks (Dark Mode)" width="100%">
      <br>
      <sub><strong>Compact Shelf &amp; 3-Card Desktop Stacks</strong> — single item &amp; stacked preview with badge count and pin indicator</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/screenshots/compact-colors-light.png" alt="8 Native Shelf Colors (Light Mode)" width="100%">
      <br>
      <sub><strong>8 Shelf Colors &amp; Native Vibrancy</strong> — Default, Blue, Purple, Pink, Red, Orange, Yellow, and Green</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <img src="docs/screenshots/detail-grid-dark.png" alt="Inline Grid Detail View with Multi-Select & Metadata" width="100%">
      <br>
      <sub><strong>Inline Detail View (Grid &amp; List)</strong> — live search, multi-select, file metadata, UTF-8/Vietnamese paths, and ⌘K Actions</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/screenshots/notch-menubar-dark.png" alt="MacBook Notch Drop Zone & Pinned/Recent Menu Bar" width="100%">
      <br>
      <sub><strong>MacBook Notch Drop Zone &amp; Menu Bar</strong> — top-center drop target with Pinned &amp; Recent Shelves</sub>
    </td>
  </tr>
</table>

---

## Features

### 5 Instant Ways to Summon a Shelf
1. **Shake While Dragging:** Shake the cursor mid-drag (`Low` / `Medium` / `High` sensitivity, zero artificial wait) with built-in **Three-Finger Drag hysteresis & locktail safety**, 120 Hz drag rate-capping, monotonic timestamps, and per-app / full-screen exclusion.
2. **Configurable Drag Modifier:** Hold `Shift`, `Option`, `Control`, or `Command` while dragging (or disable) — ideal for Trackpad users, with stationary `.flagsChanged` detection and zero pre-held false triggers.
3. **MacBook Notch / Top-Edge Drop Zone:** Drag files straight into the MacBook Notch (with automatic top-edge fallback on non-notched displays) to drop into a shelf effortlessly.
4. **Menu Bar Icon Drop:** Drop files, images, text, or links directly onto the QuickShelf menu bar icon to create a shelf immediately.
5. **Sequoia-Safe Carbon Global Hotkeys:** Summon shelves from any Space or app with customizable Carbon hotkeys (`⌃⌥Space`, `⌃⌥V`, `⌃⌥R`, `⌃⌥H`) engineered to avoid macOS 15 Sequoia `-9868` Option-only conflicts.

### Native macOS Craftsmanship & Visual Architecture
- **3-Tier Adaptive Glass & Vibrancy:** Automatically renders with **`NSGlassEffectView`** (Liquid Glass on macOS 26+), **`NSVisualEffectView`** (macOS 14–15), or an opaque **Reduce Transparency** fallback while respecting macOS Light/Dark appearance and Reduce Motion.
- **8 Shelf Colors:** Color-code simultaneous shelves in **Default, Blue, Purple, Pink, Red, Orange, Yellow, or Green** to keep projects visually distinct.
- **3-Card Desktop Stacks:** Compact shelves stack up to 3 layered thumbnail cards with a live item-count badge, spring motion physics, subtle haptic/sound feedback, and Option-hold close-to-clear morphing.
- **4 Content Categories:** Files & folders (full UTF-8 / Vietnamese diacritics, spaces, `#`, `%`, symlinks, `NSFilePromiseReceiver` & `NSFilePromiseProvider`), plain & RTF text, images (PNG/TIFF/JPEG/HEIC/WebP), and URLs with titles.

### Inline Detail View, Quick Look, Docking & Command Bar
- **Inline Grid & List Detail View (`Tab`):** Expand any shelf in place to inspect items in Grid or List mode with pixel dimensions, PDF page counts, file sizes, live search (`⌘F`), multi-selection, and inline shelf renaming (`Return` / `⌘R`).
- **Native Quick Look (`Space`):** Preview images, PDFs, text, and documents directly from any shelf using macOS's native `QLPreviewPanel` responder chain.
- **Dock to Screen Edge (`⇧D` / `⇧←` / `⇧→`):** Snap shelves flush against the left or right display edge as sleek edge tabs with optional auto-retract.
- **`⌘K` Command Bar:** Diacritic-insensitive fuzzy-search palette (`⌘K` or `⇧↩`) for instant keyboard access to all Quick Actions, shelf controls, color swatches, and Open With targets.

### 8 100%-Offline Native macOS Quick Actions
Run directly on selected or all shelf items with native macOS frameworks — zero cloud uploads, zero external binaries:
1. **Compress to ZIP** — Bundle selected files/folders into a clean `.zip` archive.
2. **Merge PDFs** — Combine multiple PDFs in order using `PDFKit` (safely rejects encrypted PDFs).
3. **Resize / Convert / Compress Images** — Batch resize (`50%`, `25%`, `Max 1920px`, `Max 1280px`, `Max 800px`), convert formats (`PNG`, `JPEG`, `HEIC`, `TIFF`), or compress via `ImageIO`.
4. **Vision OCR** — Extract text from images on-device via Apple's `Vision` framework and copy straight to the clipboard.
5. **Batch Rename** — Add prefixes/suffixes, find & replace, or sequentially number files cleanly.
6. **Open With** — Launch items in any compatible installed macOS application resolved via LaunchServices.
7. **Native Share Sheet** — Hand items directly to AirDrop, Mail, Messages, Notes, and system share extensions (`NSSharingServicePicker`).
8. **Safe Move to Trash** — Move files to macOS Trash (`NSFileManager.trashItem`) with an optional confirmation safeguard.

### Persistence, Menu Bar & 5-Tab Settings
- **Recent & Pinned Shelves:** Pin frequently used shelves (`⌘P`) or reopen recently closed shelves directly from the Menu Bar (or `⌃⌥R`), with live disk availability monitoring (`FileAvailabilityMonitor`) that tracks externally moved or deleted files safely.
- **5-Tab Native Settings Window (`⌘,`):**
  - **General:** Keep shelf open after drag, always copy files, Trash confirmation, empty-shelf auto-dismiss delay, Recent Shelves limit, Menu Bar icon, and Launch at Login (`SMAppService`).
  - **Triggers:** Shake sensitivity (`Low` / `Medium` / `High`), drag modifier key, MacBook Notch & top-edge fallback, and Menu Bar icon drop.
  - **Appearance:** Default shelf color, default Detail layout (`Grid` / `List`), item metadata, outside-click collapse, screen-edge snap, docked auto-retract, haptics, and sound effects.
  - **Ignored Apps:** Exclude creative/full-screen apps (pre-configured for Figma, Photoshop, Illustrator, Blender, Sketch, Final Cut Pro) and toggle full-screen suppression.
  - **Shortcuts:** Live shortcut recorder for all 4 Carbon Global Hotkeys with Sequoia conflict warnings and one-click reset.

---

## Privacy & Reliability Guarantee

- **Zero TCC Prompts:** Never requests Accessibility (`AXIsProcessTrusted`) or Input Monitoring permissions.
- **100% Offline & Zero Dependencies:** Built purely on Apple system frameworks (`AppKit`, `Carbon`, `ImageIO`, `PDFKit`, `QuickLookUI`, `ServiceManagement`, `Vision`) with automated CI checks ensuring zero networking API references in `Sources/`.
- **Data Safety First:** Removing items, clearing a shelf, or cancelling a drag never modifies or deletes original files on disk (Trash is strictly an explicit action).
- **Lightweight Footprint:** `LSUIElement` menu-bar utility idling at ~53 MB RSS and verified across 250-cycle headless lifecycle & memory stability stress probes.

---

## Keyboard Shortcuts

### Global Hotkeys (Customizable in Settings → Shortcuts)

| Shortcut | Action |
| :--- | :--- |
| `⌃⌥Space` | New Empty Shelf |
| `⌃⌥V` | New Shelf from Clipboard |
| `⌃⌥R` | Reopen Last Closed Shelf |
| `⌃⌥H` | Hide / Show All Shelves |

### Focused Shelf Shortcuts

| Shortcut | Action |
| :--- | :--- |
| `Tab` | Toggle Compact / Inline Detail View |
| `Space` | Quick Look Preview |
| `⌘K` / `⇧↩` | Open Command Bar |
| `⇧D` | Toggle Dock to Nearest Screen Edge |
| `⇧←` / `⇧→` | Dock to Left / Right Screen Edge (or extend selection in Detail View) |
| `⌘P` | Pin / Unpin Shelf |
| `⌘F` | Search Items in Detail View |
| `Return` / `⌘R` | Inline Rename Shelf |
| `⌘V` / `⌘C` / `⌘A` | Paste from Clipboard / Copy Selected / Select All |
| `⌘O` | Open Selected Item(s) |
| `Delete` | Remove Selected Item(s) from Shelf (non-destructive) |
| `⌘Delete` | Move Selected File(s) to Trash |
| `⌘N` | Open Another New Shelf |
| `⌘W` / `Esc` | Dismiss Overlay / Close Shelf |
| Hold `Option` + `×` | Clear All Items Without Closing Shelf |

---

## Requirements

- **macOS 14.0+** (Apple Silicon `arm64` or Intel)
- **Swift 6 toolchain** (Xcode or Apple Command Line Tools)

---

## Build, Test, and Install Locally

1. **Run the full headless Swift Testing suite (152 tests across 17 suites):**
   ```bash
   QUICKSHELF_HEADLESS_TEST=1 ./scripts/test.sh
   ```

2. **(Optional, recommended once) Create a stable local Code Signing certificate** so macOS preserves Full Disk Access / folder permissions across future rebuilds:
   ```bash
   ./scripts/setup_local_signing.sh
   ```

3. **Build and sign `dist/QuickShelf.app` (auto-uses `"QuickShelf Local Code Signing"` if installed, otherwise ad-hoc):**
   ```bash
   ./scripts/build_app.sh
   ```

4. **Run headless E2E lifecycle, 250-cycle memory stability, idle RSS, SIGTERM, and offline audits:**
   ```bash
   QUICKSHELF_HEADLESS_TEST=1 ./scripts/verify_live_app.sh
   ```

5. **Install into `/Applications` & launch:**
   ```bash
   ditto dist/QuickShelf.app /Applications/QuickShelf.app
   /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f /Applications/QuickShelf.app
   open -a /Applications/QuickShelf.app
   ```
