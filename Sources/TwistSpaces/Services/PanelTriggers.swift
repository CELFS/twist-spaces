import AppKit
import Carbon

struct PanelEdgeTrigger {
    private var screenFrame: CGRect?
    private var enteredAt: ContinuousClock.Instant?
    private var attempts = 0

    mutating func update(screen: CGRect?, delay: Duration, now: ContinuousClock.Instant = .now,
                         show: () -> Bool) {
        if screenFrame != screen {
            screenFrame = screen
            enteredAt = now
            attempts = 0
        }
        guard screen != nil, let enteredAt, enteredAt.duration(to: now) >= delay else { return }
        attempts += 1
        // Retry a failed presentation once. A deliberate dismissal still requires a new edge entry.
        self.enteredAt = show() || attempts >= 2 ? nil : now
    }
}

@MainActor
final class PanelTriggers {
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var timer: Timer?
    private var edge = PanelEdgeTrigger()
    var show: (() -> Bool)?
    var toggle: (() -> Void)?
    var shortcutFailed: (() -> Void)?

    init() {
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, context in
            guard let context else { return OSStatus(eventNotHandledErr) }
            MainActor.assumeIsolated {
                Unmanaged<PanelTriggers>.fromOpaque(context).takeUnretainedValue().toggle?()
            }
            return noErr
        }, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }

    func configure(_ settings: PanelSettings) {
        if !settings.shortcutEnabled, let hotKey { UnregisterEventHotKey(hotKey); self.hotKey = nil }
        if settings.shortcutEnabled, hotKey == nil {
            // Register one explicit shortcut instead of monitoring arbitrary keyboard input.
            let status = RegisterEventHotKey(UInt32(kVK_Space), UInt32(controlKey | optionKey),
                EventHotKeyID(signature: 0x54575350, id: 1), GetApplicationEventTarget(), 0, &hotKey)
            if status != noErr { shortcutFailed?() }
        }
        guard settings.edgeEnabled != (timer != nil) else { return }
        timer?.invalidate()
        timer = nil
        edge = PanelEdgeTrigger()
        guard settings.edgeEnabled else { return }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self, weak settings] _ in
            MainActor.assumeIsolated {
                guard let self, let settings else { return }
                let point = NSEvent.mouseLocation
                let screen = NSScreen.screens.first { screen in
                    NSMouseInRect(point, screen.frame, false)
                        && point.y >= screen.visibleFrame.minY && point.y <= screen.visibleFrame.maxY
                        && (settings.leftSide ? point.x <= screen.frame.minX + 2 : point.x >= screen.frame.maxX - 2)
                }
                self.edge.update(screen: screen?.frame, delay: .seconds(settings.edgeDelay)) {
                    self.show?() == true
                }
            }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        if let hotKey { UnregisterEventHotKey(hotKey); self.hotKey = nil }
        if let handler { RemoveEventHandler(handler); self.handler = nil }
    }
}
