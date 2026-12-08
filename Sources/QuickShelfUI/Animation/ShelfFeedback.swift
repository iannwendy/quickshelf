import AppKit
import QuickShelfCore

public enum ShelfHapticEvent: Sendable {
    case shelfSummoned
    case dragEntered
    case itemDropped
    case edgeSnap
    case actionCompleted
    case sliderDetent
}

@MainActor
public enum ShelfFeedback {
    public static var hapticsEnabled: Bool = true
    public static var soundsEnabled: Bool = false

    /// Deterministic mapping for Force Touch haptics matching Dropover Blueprint Section 2.3.
    public static func hapticSpec(
        for event: ShelfHapticEvent
    ) -> (pattern: NSHapticFeedbackManager.FeedbackPattern, performanceTime: NSHapticFeedbackManager.PerformanceTime) {
        switch event {
        case .shelfSummoned:
            return (.alignment, .now)
        case .dragEntered:
            return (.generic, .default)
        case .itemDropped:
            return (.alignment, .now)
        case .edgeSnap:
            return (.alignment, .now)
        case .actionCompleted:
            return (.generic, .now)
        case .sliderDetent:
            return (.levelChange, .default)
        }
    }

    /// Subtle native macOS system sound cue names when `soundsEnabled == true`.
    public static func soundName(for event: ShelfHapticEvent) -> NSSound.Name? {
        switch event {
        case .itemDropped:
            return NSSound.Name("Pop")
        case .actionCompleted:
            return NSSound.Name("Tink")
        case .edgeSnap:
            return NSSound.Name("Morse")
        case .shelfSummoned, .dragEntered, .sliderDetent:
            return nil
        }
    }

    /// Performs haptic and optional subtle sound feedback. Strictly a no-op under headless/test execution.
    public static func perform(_ event: ShelfHapticEvent) {
        guard !HeadlessRuntime.isHeadless(),
              NSApplication.shared.activationPolicy() != .prohibited else {
            return
        }

        if hapticsEnabled {
            let spec = hapticSpec(for: event)
            NSHapticFeedbackManager.defaultPerformer.perform(spec.pattern, performanceTime: spec.performanceTime)
        }

        if soundsEnabled,
           let name = soundName(for: event),
           let sound = NSSound(named: name)?.copy() as? NSSound {
            sound.volume = 0.25
            sound.play()
        }
    }
}
