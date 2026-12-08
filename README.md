<p align="center">
  <img src="Resources/AppIcon.png" alt="QuickShelf App Icon" width="128" height="128">
</p>

<h1 align="center">QuickShelf</h1>

<p align="center">
  A fast, lightweight, 100% local macOS floating drag-and-drop shelf utility written from scratch in Swift 6 and AppKit.
</p>

---

## Features

- **Instant Trigger (0s Wait):** Shake the cursor while dragging (`<= 300 ms` latency, zero artificial 3-second delay) or **hold `Shift` while dragging** to spawn a non-activating floating shelf right beside the pointer.
- **4 Content Categories:** Files & folders (full UTF-8 / Vietnamese diacritics, spaces, `#`, `%`, symlinks), plain & RTF text, images (`NSFilePromiseProvider` + PNG/TIFF), and URLs (with titles).
- **Multiple Simultaneous Shelves:** Open and manage independent floating shelves across all Spaces, Full-Screen apps, and Open/Save dialogs.
- **Quick Daily Workflow:**
  - Drag single items or use **Drag All** (native `.pile` stack formation).
  - Right-click any shelf item for **Reveal in Finder**, **Copy Path / Text / URL / Image**, or **Remove from Shelf**.
  - Press `⌘V` on a focused shelf (or use **New Shelf from Clipboard** in the menu bar) to turn clipboard contents into draggable shelf items.
  - Press `Esc` or click **Close** to dismiss; enable **Launch at Login** (`SMAppService`) directly from the menu bar.
- **Data Safety First:** Removing items, clearing a shelf, or cancelling a drag mid-way never modifies or deletes original files on disk.
- **100% Local & Offline:** Zero third-party dependencies, zero network calls, zero Accessibility/Input Monitoring TCC prompts required, and low idle memory footprint (`LSUIElement` menu-bar utility).

## Requirements

- macOS 14.0+ (Apple Silicon `arm64` or Intel)
- Swift 6 toolchain (Xcode or Apple Command Line Tools)

## Build, Test, and Install Locally

1. **Run the headless automated test suite (47 Swift Testing tests across 10 suites):**
   ```bash
   ./scripts/test.sh
   ```

2. **Build and ad-hoc sign `dist/QuickShelf.app` (with `AppIcon.icns`):**
   ```bash
   ./scripts/build_app.sh
   ```

3. **Run headless E2E lifecycle, 250-cycle memory stability, and offline verification:**
   ```bash
   ./scripts/verify_live_app.sh
   ```

4. **Install & launch:**
   ```bash
   ditto dist/QuickShelf.app /Applications/QuickShelf.app
   open -a /Applications/QuickShelf.app
   ```

## Usage

- **Shake while dragging:** Drag any file, folder, text selection, image, or link and shake the cursor back and forth to open a shelf immediately.
- **Hold `Shift` while dragging:** Ideal for Trackpad users — press `Shift` mid-drag to pop open a shelf with zero false triggers.
- **Menu bar icon:** Open a new shelf, create a shelf from Clipboard, close all shelves, toggle Shake / Shift triggers, or enable **Launch at Login**.
