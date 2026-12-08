import AppKit
import Darwin
import Foundation
import Testing
@testable import QuickShelfCore
@testable import QuickShelfUI

@Suite("Memory Stability Tests", .serialized)
@MainActor
struct MemoryStabilityTests {
    private func currentResidentMemoryBytes() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return info.resident_size
    }

    private func drainRunLoopBriefly() {
        autoreleasepool {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
        }
    }

    private func makeSamplePNGData() -> Data {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 32,
            pixelsHigh: 32,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.systemTeal.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: 32, height: 32)).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }

    @Test("260 open/populate/close cycles release all controllers/panels/views and keep RSS bounded")
    func openCloseCyclesDoNotLeakOrGrowMemory() throws {
        ensureTestAppInitialized()

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuickShelfMemTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sampleFile = tempDir.appendingPathComponent("bộ nhớ.txt")
        try Data("Memory cycle payload".utf8).write(to: sampleFile)
        let samplePNG = makeSamplePNGData()

        let coordinator = AppCoordinator(shelfConfiguration: ShelfConfiguration(isHeadlessTesting: true))
        coordinator.start(installMenuBar: false, startShakeMonitor: false)
        defer { coordinator.stop() }

        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)

        struct WeakProbe {
            weak var controller: ShelfWindowController?
            weak var panel: ShelfPanel?
            weak var dropView: ShelfDropView?
        }

        // Warmup 20 cycles so one-time AppKit/WindowServer caches stabilize before baseline RSS
        for cycle in 0..<20 {
            autoreleasepool {
                let store = coordinator.shelfManager.openShelf(
                    reason: cycle.isMultiple(of: 2) ? .shake : .manual,
                    cursorLocation: CGPoint(x: 400, y: 400),
                    visibleFrame: visible
                )
                store.append(payloads: [
                    .file(FilePayload(url: sampleFile, displayName: sampleFile.lastPathComponent, isDirectory: false, fileSizeBytes: 20)),
                    .text(TextPayload(plainText: "Warmup #\(cycle)")),
                    .image(ImagePayload(pngData: samplePNG, pixelWidth: 32, pixelHeight: 32, suggestedFileName: "w.png")),
                    .url(URLPayload(url: URL(string: "https://example.com/\(cycle)")!, title: "Warmup"))
                ])
                if let ctrl = coordinator.shelfManager.presenter(for: store.id) as? ShelfWindowController {
                    ctrl.dropView.refreshItems()
                }
                coordinator.shelfManager.closeShelf(id: store.id)
            }
            drainRunLoopBriefly()
        }

        let baselineRSS = currentResidentMemoryBytes()
        #expect(baselineRSS > 0)

        var probes: [WeakProbe] = []
        let totalCycles = 260

        for cycle in 0..<totalCycles {
            autoreleasepool {
                let store = coordinator.shelfManager.openShelf(
                    reason: cycle.isMultiple(of: 2) ? .shake : .manual,
                    cursorLocation: CGPoint(x: 320 + CGFloat(cycle % 10) * 12, y: 420),
                    visibleFrame: visible
                )
                let ctrl = coordinator.shelfManager.presenter(for: store.id) as? ShelfWindowController
                if cycle.isMultiple(of: 20) || cycle >= totalCycles - 10 {
                    probes.append(WeakProbe(controller: ctrl, panel: ctrl?.panel, dropView: ctrl?.dropView))
                }

                store.append(payloads: [
                    .file(FilePayload(url: sampleFile, displayName: sampleFile.lastPathComponent, isDirectory: false, fileSizeBytes: 20)),
                    .text(TextPayload(plainText: "Cycle #\(cycle) text payload")),
                    .image(ImagePayload(pngData: samplePNG, pixelWidth: 32, pixelHeight: 32, suggestedFileName: "c\(cycle).png")),
                    .url(URLPayload(url: URL(string: "https://example.com/cycle/\(cycle)")!, title: "Cycle \(cycle)"))
                ])
                ctrl?.dropView.refreshItems()
                coordinator.shelfManager.closeShelf(id: store.id)
            }

            if cycle.isMultiple(of: 25) {
                drainRunLoopBriefly()
            }
        }

        // Final runloop + autorelease drain
        for _ in 0..<10 {
            drainRunLoopBriefly()
        }

        #expect(coordinator.shelfManager.stores.isEmpty)
        #expect(coordinator.shelfManager.orderedShelfIDs.isEmpty)

        for (idx, probe) in probes.enumerated() {
            #expect(probe.controller == nil, "ShelfWindowController leaked at probe \(idx)")
            #expect(probe.panel == nil, "ShelfPanel leaked at probe \(idx)")
            #expect(probe.dropView == nil, "ShelfDropView leaked at probe \(idx)")
        }

        let finalRSS = currentResidentMemoryBytes()
        let deltaBytes: Int64 = Int64(finalRSS) - Int64(baselineRSS)
        let maxAllowedGrowthBytes: Int64 = 48 * 1024 * 1024 // 48 MB strict upper bound over 260 populated cycles
        #expect(deltaBytes < maxAllowedGrowthBytes, "RSS grew by \(deltaBytes / (1024 * 1024)) MB (baseline \(baselineRSS), final \(finalRSS))")
    }

    @Test("P1-09: 150 full Dropover cycles (detail Grid/List + dock/undock + Quick Look + Command Bar) leak zero objects")
    func fullDropoverLifecycleCyclesLeakZeroObjects() throws {
        ensureTestAppInitialized()

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuickShelfDropoverMem-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sampleFile = tempDir.appendingPathComponent("report.txt")
        try Data("Dropover lifecycle test".utf8).write(to: sampleFile)
        let samplePNG = makeSamplePNGData()

        let coordinator = AppCoordinator(shelfConfiguration: ShelfConfiguration(isHeadlessTesting: true))
        coordinator.start(installMenuBar: false, startShakeMonitor: false)
        defer { coordinator.stop() }

        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)

        struct FullProbe {
            weak var controller: ShelfWindowController?
            weak var panel: ShelfPanel?
            weak var dropView: ShelfDropView?
            weak var detailView: ShelfDetailView?
            weak var dockController: ShelfDockController?
            weak var quickLook: QuickLookCoordinator?
            weak var store: ShelfStore?
        }

        var probes: [FullProbe] = []

        for cycle in 0..<150 {
            autoreleasepool {
                let store = coordinator.shelfManager.openShelf(
                    reason: .manual,
                    cursorLocation: CGPoint(x: 420 + CGFloat(cycle % 8) * 10, y: 460),
                    visibleFrame: visible
                )
                guard let ctrl = coordinator.shelfManager.presenter(for: store.id) as? ShelfWindowController else {
                    return
                }
                ctrl.setVisibleFrameForTesting(visible)

                if cycle.isMultiple(of: 10) || cycle >= 140 {
                    probes.append(FullProbe(
                        controller: ctrl,
                        panel: ctrl.panel,
                        dropView: ctrl.dropView,
                        detailView: ctrl.dropView.detailView,
                        dockController: ctrl.dockController,
                        quickLook: ctrl.quickLookCoordinator,
                        store: store
                    ))
                }

                _ = store.append(payloads: [
                    .file(FilePayload(url: sampleFile, displayName: sampleFile.lastPathComponent, isDirectory: false, fileSizeBytes: 23)),
                    .text(TextPayload(plainText: "Cycle \(cycle) note")),
                    .image(ImagePayload(pngData: samplePNG, pixelWidth: 32, pixelHeight: 32, suggestedFileName: "img\(cycle).png")),
                    .url(URLPayload(url: URL(string: "https://example.com/\(cycle)")!, title: "Link \(cycle)"))
                ])
                ctrl.handleDropViewUpdate()

                // Exercise Detail View Grid & List + selection
                ctrl.setDetailExpanded(true, animated: false)
                ctrl.dropView.detailView.selectAll()
                ctrl.dropView.detailView.layoutMode = .list
                ctrl.dropView.layoutSubtreeIfNeeded()

                // Exercise Command Bar & Quick Look
                ctrl.dropView.openCommandBar()
                ctrl.quickLookCoordinator.openPreview(for: [store.items[0]], selectedIndex: 0)

                // Exercise Dock -> Undock -> Mid-transition Close
                ctrl.dock(to: cycle.isMultiple(of: 2) ? .left : .right, animated: false)
                ctrl.undock(animated: false)
                ctrl.setDetailExpanded(false, animated: false)

                coordinator.shelfManager.closeShelf(id: store.id)
            }

            if cycle.isMultiple(of: 20) {
                drainRunLoopBriefly()
            }
        }

        for _ in 0..<12 {
            drainRunLoopBriefly()
        }

        #expect(coordinator.shelfManager.stores.isEmpty)
        for (idx, probe) in probes.enumerated() {
            #expect(probe.controller == nil, "ShelfWindowController leaked at probe \(idx)")
            #expect(probe.panel == nil, "ShelfPanel leaked at probe \(idx)")
            #expect(probe.dropView == nil, "ShelfDropView leaked at probe \(idx)")
            #expect(probe.detailView == nil, "ShelfDetailView leaked at probe \(idx)")
            #expect(probe.dockController == nil, "ShelfDockController leaked at probe \(idx)")
            #expect(probe.quickLook == nil, "QuickLookCoordinator leaked at probe \(idx)")
            #expect(probe.store == nil, "ShelfStore leaked at probe \(idx)")
        }
    }
}
