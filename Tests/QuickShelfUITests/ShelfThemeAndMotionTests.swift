import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import QuickShelfCore
@testable import QuickShelfUI

@Suite("Shelf Theme, Surface, Motion & Compact Views Tests", .serialized)
@MainActor
struct ShelfThemeAndMotionTests {
    private func makeTestPNGData(width: Int = 32, height: Int = 32, color: NSColor = .systemBlue) -> Data {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .calibratedRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        color.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }

    private func makeTestPDFFile(in dir: URL, name: String = "Sample.pdf") throws -> URL {
        let url = dir.appendingPathComponent(name)
        var mediaBox = CGRect(x: 0, y: 0, width: 200, height: 260)
        guard let consumer = CGDataConsumer(url: url as CFURL),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw NSError(domain: "ShelfThemeAndMotionTests", code: 1)
        }
        ctx.beginPDFPage(nil)
        ctx.setFillColor(CGColor(red: 0.96, green: 0.97, blue: 1.0, alpha: 1.0))
        ctx.fill(mediaBox)
        ctx.setFillColor(CGColor(red: 0.15, green: 0.35, blue: 0.78, alpha: 1.0))
        ctx.fill(CGRect(x: 24, y: 180, width: 152, height: 36))
        ctx.endPDFPage()
        ctx.closePDF()
        return url
    }

    private func relativeLuminance(of color: NSColor) -> CGFloat {
        let srgb = color.usingColorSpace(.sRGB) ?? color
        return 0.2126 * srgb.redComponent + 0.7152 * srgb.greenComponent + 0.0722 * srgb.blueComponent
    }

    // MARK: - Appearance & Color Palette

    @Test("ShelfAppearance exposes Dropover geometry tokens while preserving legacy tokens")
    func appearanceGeometryTokens() {
        ensureTestAppInitialized()
        #expect(ShelfAppearance.compactSize == CGSize(width: 196, height: 196))
        #expect(ShelfAppearance.compactCornerRadius == 24)
        #expect(ShelfAppearance.detailGridWidth == 328)
        #expect(ShelfAppearance.detailListWidth == 308)
        #expect(ShelfAppearance.detailMaxHeight == 420)
        #expect(ShelfAppearance.detailCornerRadius == 22)
        #expect(ShelfAppearance.dockedTabSize == CGSize(width: 26, height: 112))
        #expect(ShelfAppearance.dockedHoverWidth == 32)
        #expect(ShelfAppearance.dockedCornerRadius == 12)
        #expect(ShelfAppearance.toastHeight == 36)
        #expect(ShelfAppearance.commandBarWidth == 296)

        // Preserved legacy constants
        #expect(ShelfAppearance.cornerRadius == 14.0)
        #expect(ShelfAppearance.rowHeight == 46.0)
    }

    @Test("ShelfColorPalette covers all 8 colors with Light/Dark adaptation and WCAG AA yellow badge contrast")
    func colorPaletteContrastAndTints() throws {
        ensureTestAppInitialized()
        let light = try #require(NSAppearance(named: .aqua))
        let dark = try #require(NSAppearance(named: .darkAqua))

        #expect(ShelfColor.allCases.count == 8)

        for color in ShelfColor.allCases {
            let glassLight = ShelfColorPalette.glassTintColor(for: color, appearance: light)
            let washLight = ShelfColorPalette.tintWashColor(for: color, appearance: light)
            let washDark = ShelfColorPalette.tintWashColor(for: color, appearance: dark)
            let rimIdle = ShelfColorPalette.rimBorderColor(for: color, isDropTargeted: false, appearance: dark)
            let rimHover = ShelfColorPalette.rimBorderColor(for: color, isDropTargeted: true, appearance: dark)
            let grabber = ShelfColorPalette.grabberColor(for: color, appearance: light)

            #expect(grabber.alphaComponent > 0.2)
            #expect(rimHover.alphaComponent >= rimIdle.alphaComponent)

            if color == .neutral {
                #expect(glassLight == nil)
                #expect(washLight.alphaComponent == 0)
                #expect(washDark.alphaComponent == 0)
            } else {
                #expect(glassLight != nil)
                #expect(washLight.alphaComponent > 0.05)
                #expect(washDark.alphaComponent > washLight.alphaComponent)
            }
        }

        // Yellow badge MUST use dark ink for WCAG AA legibility; other badges use white ink
        let yellowFg = ShelfColorPalette.badgeForegroundColor(for: .yellow)
        let blueFg = ShelfColorPalette.badgeForegroundColor(for: .blue)
        let neutralFg = ShelfColorPalette.badgeForegroundColor(for: .neutral)
        #expect(relativeLuminance(of: yellowFg) < 0.15)
        #expect(relativeLuminance(of: blueFg) > 0.90)
        #expect(relativeLuminance(of: neutralFg) > 0.90)
    }

    @Test("ShelfColorSwatchBar lays out 8 swatches without ambiguity and notifies selection")
    func colorSwatchBarSelection() {
        ensureTestAppInitialized()
        var chosen: [ShelfColor] = []
        let bar = ShelfColorSwatchBar(selectedColor: .neutral) { color in
            chosen.append(color)
        }
        bar.frame = NSRect(origin: .zero, size: bar.intrinsicContentSize)
        bar.layoutSubtreeIfNeeded()

        #expect(bar.mouseDownCanMoveWindow == false)
        #expect(bar.hasAmbiguousLayout == false)

        bar.selectedColor = .purple
        #expect(bar.selectedColor == .purple)
        #expect(chosen.isEmpty) // Programmatic assignment does not fire user click callback
    }

    // MARK: - PassThroughViews & P0-05 mouseDownCanMoveWindow

    @Test("PassThroughViews block hit-testing and mouseDownCanMoveWindow across compact stack & header controls")
    func passThroughViewsAndWindowDragInvariants() {
        ensureTestAppInitialized()

        let nonHit = NonHitTestingView(frame: NSRect(x: 0, y: 0, width: 40, height: 40))
        let img = PassThroughImageView(frame: NSRect(x: 0, y: 0, width: 40, height: 40))
        let label = PassThroughTextField.makeLabel("File.pdf")
        label.frame = NSRect(x: 0, y: 0, width: 80, height: 18)
        let stack = PassThroughStackView(frame: NSRect(x: 0, y: 0, width: 80, height: 40))
        let button = NonMovableControlButton(frame: NSRect(x: 0, y: 0, width: 20, height: 20))

        #expect(nonHit.hitTest(NSPoint(x: 10, y: 10)) == nil)
        #expect(img.hitTest(NSPoint(x: 10, y: 10)) == nil)
        #expect(label.hitTest(NSPoint(x: 10, y: 10)) == nil)
        #expect(stack.hitTest(NSPoint(x: 10, y: 10)) == nil)
        #expect(nonHit.mouseDownCanMoveWindow == false)
        #expect(img.mouseDownCanMoveWindow == false)
        #expect(label.mouseDownCanMoveWindow == false)
        #expect(stack.mouseDownCanMoveWindow == false)
        #expect(button.mouseDownCanMoveWindow == false)

        // Compact stack view: EVERY probe point inside populated 3-card stack must NOT move window!
        let stackView = ShelfCompactStackView(frame: NSRect(x: 0, y: 0, width: 176, height: 124))
        let items = [
            ShelfItem(payload: .text(TextPayload(plainText: "Top note"))),
            ShelfItem(payload: .url(URLPayload(url: URL(string: "https://example.com")!, title: "Example"))),
            ShelfItem(payload: .image(ImagePayload(pngData: makeTestPNGData(), pixelWidth: 32, pixelHeight: 32, suggestedFileName: "Shot.png")))
        ]
        stackView.update(items: items, animateDropIn: false)
        stackView.layoutSubtreeIfNeeded()
        defer { stackView.cancelPendingThumbnails() }

        let probePoints = [
            NSPoint(x: 88, y: 62),  // Center of top card
            NSPoint(x: 68, y: 55),  // Left fanned card
            NSPoint(x: 108, y: 55), // Right fanned card
            NSPoint(x: 130, y: 100) // Count badge area
        ]
        for pt in probePoints {
            let hit = stackView.hitTest(pt)
            #expect(hit === stackView)
            #expect(hit?.mouseDownCanMoveWindow == false)
        }

        // Compact header: grabber center moves window, interactive buttons do NOT!
        let header = ShelfCompactHeaderView(frame: NSRect(x: 0, y: 0, width: 196, height: 32))
        header.layoutSubtreeIfNeeded()
        let grabberHit = header.hitTest(NSPoint(x: 98, y: 16))
        #expect(grabberHit === header)
        #expect(grabberHit?.mouseDownCanMoveWindow == true)

        for control in [header.closeButton, header.pinButton, header.moreButton] {
            let center = NSPoint(x: control.frame.midX, y: control.frame.midY)
            let hit = header.hitTest(center)
            #expect(hit === control)
            #expect(hit?.mouseDownCanMoveWindow == false)
        }
    }

    // MARK: - ShelfSurfaceView 3-Tier Glass, Reduce Transparency & Offscreen Preview

    @Test("ShelfSurfaceView switches tiers cleanly, respects NSGlassEffectView.contentView, and renders Light/Dark offscreen")
    func surfaceViewTiersAndOffscreenRendering() throws {
        ensureTestAppInitialized()
        let surface = ShelfSurfaceView(cornerRadius: 24, shelfColor: .blue)
        surface.frame = NSRect(origin: .zero, size: ShelfAppearance.compactSize)
        defer { surface.teardown() }

        let childLabel = PassThroughTextField.makeLabel("Glass Check")
        surface.contentContainer.addSubview(childLabel)
        NSLayoutConstraint.activate([
            childLabel.centerXAnchor.constraint(equalTo: surface.contentContainer.centerXAnchor),
            childLabel.centerYAnchor.constraint(equalTo: surface.contentContainer.centerYAnchor)
        ])
        surface.layoutSubtreeIfNeeded()

        #expect(surface.hasAmbiguousLayout == false)

        if #available(macOS 26.0, *) {
            if !surface.isReduceTransparencyActive {
                #expect(surface.activeRenderingTier == .liquidGlass)
                // Verify NSGlassEffectView embeds via `contentView`, never arbitrary subview
                let glassViews = surface.subviews.compactMap { $0 as? NSGlassEffectView }
                #expect(glassViews.count == 1)
                #expect(glassViews[0].contentView != nil)
                #expect(surface.contentContainer.isDescendant(of: glassViews[0].contentView!))
                #expect(surface.contentContainer.bounds.size == ShelfAppearance.compactSize)
            }
        }

        // Masked edge for docked tab uses asymmetric path + visual effect tier and MUST NOT collapse contentContainer
        surface.maskedEdge = .left
        surface.layoutSubtreeIfNeeded()
        if !surface.isReduceTransparencyActive {
            #expect(surface.activeRenderingTier == .visualEffect)
        }
        #expect(surface.contentContainer.bounds.size == ShelfAppearance.compactSize)
        #expect(abs(childLabel.frame.midX - ShelfAppearance.compactSize.width / 2.0) < 2.0)
        #expect(abs(childLabel.frame.midY - ShelfAppearance.compactSize.height / 2.0) < 2.0)
        let maskImg = ShelfSurfaceView.makeNineSliceMaskImage(cornerRadius: 12, maskedEdge: .left)
        #expect(maskImg != nil)
        #expect((maskImg?.capInsets.top ?? 0) >= 12)

        // Tier 3: Reduce Transparency override preserves full bounds & child centering
        surface.maskedEdge = nil
        surface.forceReduceTransparency = true
        surface.layoutSubtreeIfNeeded()
        #expect(surface.activeRenderingTier == .opaqueReduceTransparency)
        #expect(childLabel.superview === surface.contentContainer)
        #expect(surface.contentContainer.bounds.size == ShelfAppearance.compactSize)
        #expect(abs(childLabel.frame.midX - ShelfAppearance.compactSize.width / 2.0) < 2.0)
        #expect(surface.hasAmbiguousLayout == false)

        // Offscreen Visual QA Preview Mode (Light & Dark bitmap render) preserves full bounds
        surface.forceReduceTransparency = false
        surface.offscreenPreviewMode = true
        surface.isDropTargeted = true

        for appearanceName: NSAppearance.Name in [.aqua, .darkAqua] {
            surface.appearance = NSAppearance(named: appearanceName)
            surface.refreshAppearance()
            surface.layoutSubtreeIfNeeded()
            #expect(surface.activeRenderingTier == .offscreenPreview)
            #expect(surface.contentContainer.bounds.size == ShelfAppearance.compactSize)
            #expect(abs(childLabel.frame.midX - ShelfAppearance.compactSize.width / 2.0) < 2.0)
            #expect(abs(childLabel.frame.midY - ShelfAppearance.compactSize.height / 2.0) < 2.0)
            #expect(surface.hasAmbiguousLayout == false)

            let rep = try #require(surface.bitmapImageRepForCachingDisplay(in: surface.bounds))
            surface.cacheDisplay(in: surface.bounds, to: rep)
            let centerPixel = try #require(rep.colorAt(x: Int(surface.bounds.midX), y: Int(surface.bounds.midY)))
            #expect(centerPixel.alphaComponent > 0.5)
        }

        // Switching BACK to live liquidGlass tier preserves full bounds & zero ambiguity
        surface.offscreenPreviewMode = false
        surface.forceReduceTransparency = nil
        surface.layoutSubtreeIfNeeded()
        #expect(surface.contentContainer.bounds.size == ShelfAppearance.compactSize)
        #expect(abs(childLabel.frame.midX - ShelfAppearance.compactSize.width / 2.0) < 2.0)
        #expect(surface.hasAmbiguousLayout == false)
    }

    // MARK: - ShelfMotion & ShelfFeedback

    @Test("ShelfMotion runs synchronously in headless mode and honors Reduce Motion")
    func motionHeadlessAndReduceMotion() {
        ensureTestAppInitialized()
        defer { ShelfMotion.reduceMotionOverrideForTesting = nil }

        #expect(ShelfMotion.isInstantHeadless == true)
        #expect(ShelfMotion.shouldAnimate == false)

        let layer = CALayer()
        layer.bounds = CGRect(x: 0, y: 0, width: 196, height: 196)
        layer.opacity = 0.0

        var popInDone = false
        ShelfMotion.animatePopIn(layer: layer) { popInDone = true }
        #expect(popInDone == true)
        #expect(layer.opacity == 1.0)
        #expect(CATransform3DEqualToTransform(layer.transform, CATransform3DIdentity))

        var popOutDone = false
        ShelfMotion.animatePopOut(layer: layer) { popOutDone = true }
        #expect(popOutDone == true)
        #expect(layer.opacity == 0.0)

        let viewA = NSView(frame: .zero)
        ShelfMotion.animateDragOutDimming(views: [viewA], dimmed: true)
        #expect(abs(viewA.alphaValue - 0.28) < 0.01)
        ShelfMotion.animateDragOutDimming(views: [viewA], dimmed: false)
        #expect(abs(viewA.alphaValue - 1.0) < 0.01)

        // Grabber pulse: inactive = 0.30, active (headless/reduceMotion) = 0.85 static
        let grabberLayer = CALayer()
        ShelfMotion.applyGrabberPulse(to: grabberLayer, isKeyWindow: false)
        #expect(abs(grabberLayer.opacity - 0.30) < 0.01)

        ShelfMotion.reduceMotionOverrideForTesting = true
        #expect(ShelfMotion.reduceMotion == true)
        ShelfMotion.applyGrabberPulse(to: grabberLayer, isKeyWindow: true)
        #expect(abs(grabberLayer.opacity - 0.85) < 0.01)
        #expect(grabberLayer.animation(forKey: ShelfMotion.grabberPulseKey) == nil)
        ShelfMotion.reduceMotionOverrideForTesting = nil

        // User "Reduce animations" preference (QA #27 P1)
        ShelfMotion.userReduceAnimations = true
        defer { ShelfMotion.userReduceAnimations = false }
        #expect(ShelfMotion.reduceMotion == true)
        #expect(ShelfMotion.shouldAnimate == false)

        // Centered transform handles zero-bounds layers safely
        let zeroLayer = CALayer()
        zeroLayer.bounds = .zero
        let zeroT = ShelfMotion.centeredTransform(for: zeroLayer, scale: 1.18, translateY: -8.0)
        #expect(zeroT.m11.isFinite && zeroT.m22.isFinite && zeroT.m42.isFinite)

        // Spring curve sanity check
        let spring = ShelfMotion.makeSpring(keyPath: "transform", stiffness: 380, damping: 24, initialVelocity: 1.8)
        #expect(spring.settlingDuration > 0.1)
        #expect(spring.settlingDuration < 1.0)
    }

    @Test("ShelfFeedback maps all haptic events and is strictly headless-safe")
    func feedbackMappingsAndHeadlessGuard() {
        ensureTestAppInitialized()
        #expect(ShelfFeedback.hapticSpec(for: .shelfSummoned).pattern == .alignment)
        #expect(ShelfFeedback.hapticSpec(for: .dragEntered).pattern == .generic)
        #expect(ShelfFeedback.hapticSpec(for: .itemDropped).pattern == .alignment)
        #expect(ShelfFeedback.hapticSpec(for: .edgeSnap).pattern == .alignment)
        #expect(ShelfFeedback.hapticSpec(for: .actionCompleted).pattern == .generic)
        #expect(ShelfFeedback.hapticSpec(for: .sliderDetent).pattern == .levelChange)

        // Must execute cleanly as a strict no-op in headless tests
        ShelfFeedback.hapticsEnabled = true
        ShelfFeedback.soundsEnabled = true
        defer { ShelfFeedback.soundsEnabled = false }
        for event in [ShelfHapticEvent.shelfSummoned, .dragEntered, .itemDropped, .edgeSnap, .actionCompleted, .sliderDetent] {
            ShelfFeedback.perform(event)
        }
    }

    // MARK: - ThumbnailCache

    @Test("ThumbnailCache renders all 4 payload types, enforces bounded LRU, and supports cancellation")
    func thumbnailCacheLRUAndCancellation() throws {
        ensureTestAppInitialized()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuickShelfThumbTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pngURL = tempDir.appendingPathComponent("photo.png")
        try makeTestPNGData(width: 64, height: 48, color: .systemOrange).write(to: pngURL)
        let pdfURL = try makeTestPDFFile(in: tempDir)

        let cache = ThumbnailCache(maxEntries: 3)
        let textItem = ShelfItem(payload: .text(TextPayload(plainText: "Quarterly planning notes\nLine two")))
        let urlItem = ShelfItem(payload: .url(URLPayload(url: URL(string: "https://developer.apple.com/macos")!, title: "macOS Docs")))
        let imgItem = ShelfItem(payload: .image(ImagePayload(pngData: makeTestPNGData(color: .systemGreen), pixelWidth: 32, pixelHeight: 32, suggestedFileName: "Clip.png")))
        let pngFileItem = ShelfItem(payload: .file(FilePayload(url: pngURL, displayName: "photo.png", isDirectory: false, fileSizeBytes: 1024)))
        let pdfFileItem = ShelfItem(payload: .file(FilePayload(url: pdfURL, displayName: "Sample.pdf", isDirectory: false, fileSizeBytes: 2048)))

        let thumbSize = CGSize(width: 80, height: 80)

        // Synchronous previews work immediately for all 4 types (critical for zero-blank first frame & Visual QA)
        for item in [textItem, urlItem, imgItem, pngFileItem, pdfFileItem] {
            let preview = cache.synchronousPreview(for: item, size: thumbSize)
            #expect(preview.size.width > 0)
            #expect(preview.size.height > 0)
        }

        // URL & Text previews adapt cleanly across List (28×28), Grid (58×58), and Compact (80×80) sizes
        for renderSize in [CGSize(width: 28, height: 28), CGSize(width: 58, height: 58), CGSize(width: 80, height: 80)] {
            let urlPreview = cache.synchronousPreview(for: urlItem, size: renderSize)
            let textPreview = cache.synchronousPreview(for: textItem, size: renderSize)
            #expect(urlPreview.size.width > 0 && urlPreview.size.height > 0)
            #expect(textPreview.size.width > 0 && textPreview.size.height > 0)
        }

        // Bounded LRU cap strictly respected (5 distinct items inserted -> <= 3 retained)
        #expect(cache.cachedCount <= 3)

        cache.clearCache()
        #expect(cache.cachedCount == 0)

        // Async request + immediate cancellation must cancel cleanly
        var lateDeliveryCalled = false
        let token = cache.requestThumbnail(for: pngFileItem, size: thumbSize) { _ in
            lateDeliveryCalled = true
        }
        cache.cancelRequest(token)
        #expect(cache.activeRequestCount == 0)

        // Drain brief RunLoop to confirm cancelled callback never fires
        let deadline = Date().addingTimeInterval(0.08)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        #expect(lateDeliveryCalled == false)
    }

    // MARK: - Compact Header, Stack, Title Button & Toast Banner

    @Test("ShelfCompactHeaderView morphs close icon on Option hold only when populated")
    func compactHeaderOptionMorphAndCallbacks() {
        ensureTestAppInitialized()
        let header = ShelfCompactHeaderView()
        header.frame = NSRect(x: 0, y: 0, width: 196, height: 32)
        header.layoutSubtreeIfNeeded()
        #expect(header.hasAmbiguousLayout == false)

        var closeEvents: [Bool] = []
        var pinToggles = 0
        var moreClicks = 0
        header.onCloseOrClear = { closeEvents.append($0) }
        header.onTogglePin = { pinToggles += 1 }
        header.onOpenMoreMenu = { _ in moreClicks += 1 }

        // Empty + Option held -> does NOT morph into Clear
        header.isEmpty = true
        header.isOptionKeyHeld = true
        #expect(header.isShowingClearMorph == false)
        header.closeButton.performClick(nil)
        #expect(closeEvents == [false])

        // Populated + Option held -> morphs into orange Clear icon & triggers clearKeepOpen == true
        header.isEmpty = false
        header.isOptionKeyHeld = true
        #expect(header.isShowingClearMorph == true)
        header.closeButton.performClick(nil)
        #expect(closeEvents == [false, true])

        // Populated + Option released -> normal Close
        header.isOptionKeyHeld = false
        #expect(header.isShowingClearMorph == false)
        header.closeButton.performClick(nil)
        #expect(closeEvents == [false, true, false])

        header.pinButton.performClick(nil)
        header.moreButton.performClick(nil)
        #expect(pinToggles == 1)
        #expect(moreClicks == 1)

        // Exact 20×20 circular button alignment (no tall vertical oval bezel expansion)
        for btn in [header.closeButton, header.pinButton, header.moreButton] {
            #expect(btn.alignmentRectInsets.top == 0)
            #expect(btn.alignmentRectInsets.bottom == 0)
            #expect(btn.alignmentRectInsets.left == 0)
            #expect(btn.alignmentRectInsets.right == 0)
            #expect(abs(btn.frame.width - 20.0) < 0.5)
            #expect(abs(btn.frame.height - 20.0) < 0.5)
        }

        // Swatch menu helper builds valid NSMenuItem with ShelfColorSwatchBar
        let swatchItem = ShelfCompactHeaderView.makeColorSwatchMenuItem(selectedColor: .green) { _ in }
        #expect(swatchItem.view is ShelfColorSwatchBar)
    }

    @Test("ShelfCompactStackView renders exact 3-card Desktop Stacks poses and count badge")
    func compactStackPosesAndBadge() {
        ensureTestAppInitialized()
        let poses1 = ShelfCompactStackView.cardPoses(forItemCount: 1)
        #expect(poses1.count == 1)
        #expect(poses1[0].rotationDegrees == 0.0)

        let poses2 = ShelfCompactStackView.cardPoses(forItemCount: 2)
        #expect(poses2.count == 2)
        #expect(poses2[0].rotationDegrees == 1.5)
        #expect(poses2[1].rotationDegrees == -6.5)

        let poses3 = ShelfCompactStackView.cardPoses(forItemCount: 5)
        #expect(poses3.count == 3)
        #expect(poses3[0].rotationDegrees == 0.0)
        #expect(poses3[1].rotationDegrees == -6.5)
        #expect(poses3[2].rotationDegrees == 7.5)

        #expect(ShelfCompactStackView.formattedBadgeText(forCount: 0) == nil)
        #expect(ShelfCompactStackView.formattedBadgeText(forCount: 1) == nil)
        #expect(ShelfCompactStackView.formattedBadgeText(forCount: 5) == "5")
        #expect(ShelfCompactStackView.formattedBadgeText(forCount: 120) == "99+")

        let stackView = ShelfCompactStackView(frame: NSRect(x: 0, y: 0, width: 176, height: 124))
        defer { stackView.cancelPendingThumbnails() }
        stackView.layoutSubtreeIfNeeded()
        #expect(stackView.hasAmbiguousLayout == false)
        #expect(stackView.visibleStackCardCount == 0)
        #expect(stackView.displayedBadgeText == nil)

        // Populate 50 items -> only top 3 cards rendered, badge shows "50"
        let fiftyItems = (0..<50).map { i in
            ShelfItem(payload: .text(TextPayload(plainText: "Snippet \(i)")))
        }
        stackView.update(items: fiftyItems, animateDropIn: true)
        stackView.layoutSubtreeIfNeeded()
        stackView.displayIfNeeded()
        #expect(stackView.visibleStackCardCount == 3)
        #expect(stackView.displayedBadgeText == "50")
        #expect(stackView.hasAmbiguousLayout == false)

        // Verify fan rotation transforms on card 1 (-6.5°) and card 2 (+7.5°) survive AppKit displayIfNeeded()!
        let t1 = stackView.cardTransformForTesting(at: 1)
        let t2 = stackView.cardTransformForTesting(at: 2)
        #expect(abs(t1.m12) > 0.05)
        #expect(abs(t2.m12) > 0.05)
        #expect(t1.m12 * t2.m12 < 0) // Opposite rotation directions (-6.5° vs +7.5°)
    }

    @Test("ShelfCompactTitleButton supports expand toggle, inline rename cancel, and clean layout")
    func compactTitleButtonStates() {
        ensureTestAppInitialized()
        let titleBtn = ShelfCompactTitleButton(frame: NSRect(x: 0, y: 0, width: 172, height: 26))
        titleBtn.titleText = "VeryLongQuarterlyPresentation_Final_v12_2026.pdf"
        titleBtn.tooltipText = "4 Items · 12.8 MB"
        titleBtn.layoutSubtreeIfNeeded()
        defer { titleBtn.stopMarquee() }

        #expect(titleBtn.hasAmbiguousLayout == false)
        #expect(titleBtn.mouseDownCanMoveWindow == false)
        #expect(titleBtn.toolTip == "4 Items · 12.8 MB")

        var expandedToggles = 0
        var committedRenames: [String?] = []
        titleBtn.onToggleExpand = { expandedToggles += 1 }
        titleBtn.onCommitRename = { committedRenames.append($0) }

        #expect(titleBtn.accessibilityPerformPress() == true)
        #expect(expandedToggles == 1)

        titleBtn.isExpanded = true
        #expect(titleBtn.isExpanded == true)

        // Empty-state chevron hiding maintains zero layout ambiguity
        titleBtn.showsExpandChevron = false
        titleBtn.titleText = "Empty Shelf"
        titleBtn.layoutSubtreeIfNeeded()
        #expect(titleBtn.showsExpandChevron == false)
        #expect(titleBtn.hasAmbiguousLayout == false)

        titleBtn.showsExpandChevron = true
        titleBtn.titleText = "5 Items"
        titleBtn.layoutSubtreeIfNeeded()
        #expect(titleBtn.hasAmbiguousLayout == false)

        titleBtn.beginInlineRename(currentName: "Deck Assets")
        #expect(titleBtn.isRenaming == true)
        titleBtn.cancelInlineRename()
        #expect(titleBtn.isRenaming == false)
        #expect(committedRenames.isEmpty)
    }

    @Test("ShelfToastBanner shows, pauses on hover, guards generation, and dismisses cleanly")
    func toastBannerLifecycleAndHoverPause() {
        ensureTestAppInitialized()
        let toast = ShelfToastBanner(frame: NSRect(x: 0, y: 0, width: 256, height: ShelfAppearance.toastHeight))
        toast.layoutSubtreeIfNeeded()
        #expect(toast.hasAmbiguousLayout == false)
        #expect(toast.isHidden == true)

        var dismissedCount = 0
        toast.onDismissed = { dismissedCount += 1 }

        toast.show(
            message: "Compressed 3 images · Saved 58%",
            symbolName: "checkmark.circle.fill",
            actionTitle: "Reveal",
            duration: 3.5
        )
        let gen1 = toast.animationGeneration
        toast.layoutSubtreeIfNeeded()
        #expect(toast.isHidden == false)
        #expect(toast.isShowing == true)
        #expect(toast.hasAmbiguousLayout == false)
        #expect(toast.intrinsicContentSize.width > 248)
        #expect(toast.intrinsicContentSize.width <= 340)

        // Hover pause & resume
        toast.setHoverPausedForTesting(true)
        #expect(toast.isCountdownPaused == true)
        toast.setHoverPausedForTesting(false)
        #expect(toast.isCountdownPaused == false)

        // Re-showing bumps monotonic generation cleanly
        toast.show(message: "Copied 2 paths", duration: 3.5)
        #expect(toast.animationGeneration > gen1)

        // Dismiss immediately fires callback exactly once
        toast.dismissImmediately()
        #expect(toast.isShowing == false)
        #expect(toast.isHidden == true)
        #expect(dismissedCount == 1)

        // Repeated dismiss is idempotent
        toast.dismissImmediately()
        #expect(dismissedCount == 1)

        // Detaching from a window mid-toast (e.g., docking a shelf) dismisses cleanly so undocking shows no stale toast
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: [.borderless],
            backing: .buffered,
            defer: true
        )
        hostWindow.isReleasedWhenClosed = false
        defer { hostWindow.close() }
        let hostContainer = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
        hostContainer.addSubview(toast)
        hostWindow.contentView = hostContainer

        toast.show(message: "Mid-dock toast", duration: 3.5)
        #expect(toast.isShowing == true)
        #expect(toast.isHidden == false)

        // Simulate docking swap (detaches hostContainer + toast from window)
        hostWindow.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 26, height: 112))
        #expect(toast.window == nil)
        #expect(toast.isShowing == false)
        #expect(toast.isHidden == true)
        #expect(dismissedCount == 2)

        // Simulate undocking re-attach: toast surface stays healthy and shows subsequent toasts cleanly
        hostWindow.contentView = hostContainer
        toast.show(message: "Post-undock toast", duration: 3.5)
        #expect(toast.isShowing == true)
        #expect(toast.isHidden == false)
        toast.dismissImmediately()
        #expect(dismissedCount == 3)
    }

    @Test("Zero retain cycles across 50 create/teardown cycles of theme and compact views")
    func zeroRetainCyclesAcrossThemeViews() {
        ensureTestAppInitialized()
        weak var lastSurface: ShelfSurfaceView?
        weak var lastHeader: ShelfCompactHeaderView?
        weak var lastStack: ShelfCompactStackView?
        weak var lastTitle: ShelfCompactTitleButton?
        weak var lastToast: ShelfToastBanner?

        for i in 0..<50 {
            autoreleasepool {
                let surface = ShelfSurfaceView(cornerRadius: 24, shelfColor: ShelfColor.allCases[i % ShelfColor.allCases.count])
                let header = ShelfCompactHeaderView()
                let stack = ShelfCompactStackView()
                let title = ShelfCompactTitleButton()
                let toast = ShelfToastBanner()

                surface.contentContainer.addSubview(header)
                surface.contentContainer.addSubview(stack)
                surface.contentContainer.addSubview(title)
                surface.contentContainer.addSubview(toast)

                stack.update(items: [ShelfItem(payload: .text(TextPayload(plainText: "Cycle \(i)")))], animateDropIn: true)
                title.titleText = "Cycle \(i)"
                toast.show(message: "Done \(i)", duration: 3.5)

                toast.dismissImmediately()
                title.stopMarquee()
                stack.cancelPendingThumbnails()
                surface.teardown()

                lastSurface = surface
                lastHeader = header
                lastStack = stack
                lastTitle = title
                lastToast = toast
            }
        }

        #expect(lastSurface == nil)
        #expect(lastHeader == nil)
        #expect(lastStack == nil)
        #expect(lastTitle == nil)
        #expect(lastToast == nil)
    }

    // MARK: - ProMotion 120Hz Motion & Analytical Spring Verification

    @Test("ProMotion 120Hz preferredFrameRateRange is configured on interactive springs and basic animations")
    func proMotionFrameRateRangesConfigured() {
        ensureTestAppInitialized()

        let spring = ShelfMotion.makeSpring(keyPath: "transform", stiffness: 380, damping: 24)
        #expect(spring.preferredFrameRateRange.minimum == 80)
        #expect(spring.preferredFrameRateRange.maximum == 120)
        #expect(spring.preferredFrameRateRange.preferred == 120)

        let interactiveBasic = ShelfMotion.makeBasic(keyPath: "opacity", duration: 0.15)
        #expect(interactiveBasic.preferredFrameRateRange.preferred == 120)
        #expect(interactiveBasic.preferredFrameRateRange.maximum == 120)

        let ambientBasic = ShelfMotion.makeBasic(keyPath: "opacity", duration: 1.4, ambient: true)
        #expect(ambientBasic.preferredFrameRateRange.preferred == 60)
        #expect(ambientBasic.preferredFrameRateRange.maximum == 60)
    }

    @Test("Analytical 1D spring converges smoothly at 120Hz, preserves velocity on retarget, and survives extreme dt")
    func analyticalSpringConvergenceAndRetargeting() {
        ensureTestAppInitialized()

        let response: CGFloat = 0.25
        let omega = (2.0 * CGFloat.pi) / response
        let stiffness = omega * omega
        let damping = 2.0 * 0.90 * omega
        let dt120: TimeInterval = 1.0 / 120.0

        // 1. Standard 120Hz expansion 196 -> 328
        var state = ShelfMotion.SpringState(value: 196.0, velocity: 0.0)
        for _ in 0..<45 { // 375ms at 120Hz
            state = ShelfMotion.stepAnalyticalSpring(
                state: state,
                target: 328.0,
                stiffness: stiffness,
                damping: damping,
                dt: dt120
            )
            #expect(state.value.isFinite)
            #expect(state.velocity.isFinite)
        }
        #expect(abs(state.value - 328.0) < 0.25)

        // 2. Interruptible mid-flight retarget preserves velocity cleanly and reverses smoothly
        var mid = ShelfMotion.SpringState(value: 196.0, velocity: 0.0)
        for _ in 0..<8 { // ~66ms toward 328
            mid = ShelfMotion.stepAnalyticalSpring(state: mid, target: 328.0, stiffness: stiffness, damping: damping, dt: dt120)
        }
        #expect(mid.velocity > 100.0)
        // Retarget back to 196 while moving upward
        for _ in 0..<55 {
            mid = ShelfMotion.stepAnalyticalSpring(state: mid, target: 196.0, stiffness: stiffness, damping: damping, dt: dt120)
            #expect(mid.value.isFinite && mid.velocity.isFinite)
        }
        #expect(abs(mid.value - 196.0) < 0.25)

        // 3. Zero/negative/huge dt resilience (sleep/wake hitch guard)
        let unchanged = ShelfMotion.stepAnalyticalSpring(state: mid, target: 500.0, stiffness: stiffness, damping: damping, dt: 0.0)
        #expect(unchanged == mid)
        let afterHitch = ShelfMotion.stepAnalyticalSpring(state: mid, target: 500.0, stiffness: stiffness, damping: damping, dt: 5.0)
        #expect(afterHitch.value.isFinite && afterHitch.velocity.isFinite)

        // 4. Headless window frame animation leaves zero active CADisplayLinks
        let panel = ShelfPanel(contentRect: NSRect(x: 100, y: 100, width: 196, height: 196))
        defer { panel.close() }
        var completed = false
        ShelfMotion.animateWindowFrame(panel, to: NSRect(x: 100, y: 100, width: 328, height: 340), duration: 0.25) {
            completed = true
        }
        #expect(completed == true)
        #expect(ShelfMotion.activeWindowAnimationCount == 0)
        ShelfMotion.cancelWindowFrameAnimation(for: panel)
        #expect(ShelfMotion.activeWindowAnimationCount == 0)
    }
}
