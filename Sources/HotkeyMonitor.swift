import AppKit
import CoreGraphics
import Foundation

/// Watches for the push-to-talk key being held.
///
/// The Fn/globe key never produces a keyDown. It only shows up as a
/// `flagsChanged` event carrying key code 63. The tap is passive (listen-only)
/// so the key keeps working normally for everything else; suppressing macOS's
/// own globe-key action is a System Settings choice, not something the app
/// should force.
///
/// A mouse button is different. Left alone, a side button also tells the
/// browser to go back a page, so the button chosen for dictation is taken out
/// of the event stream. That needs an active tap, and it gets one of its own,
/// covering only the extra mouse buttons: keystrokes never pass through a
/// filter that could hold them up.
final class HotkeyMonitor {
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var mouseTap: CFMachPort?
    private var mouseSource: CFRunLoopSource?
    private var isDown = false
    private var health: Timer?

    private let keyCode: Int64
    private let flagMask: UInt64
    private let usesMouse: Bool
    /// Counted from zero, as Core Graphics does. Nil until one is chosen.
    private var mouseButton: Int64?
    /// Whether the hardware button state agreed with the last press. The
    /// watchdog only trusts that reading once it has been seen to be right.
    private var mouseStateIsReadable = false

    /// The first side button pressed while none was set. Called on the main
    /// queue, before `onPress` for that same press.
    var onMouseButtonChosen: ((Int) -> Void)?

    /// kVK_Escape. Watched so a dictation started by accident can be thrown away
    /// before it pastes into whatever had focus.
    private static let escapeKeyCode: Int64 = 53

    var onPress: (() -> Void)?
    var onRelease: (() -> Void)?
    var onCancelKey: (() -> Void)?

    /// Called when the tap was found disabled and had to be re-armed, so the
    /// menu can stop claiming everything is fine if it keeps happening.
    var onTapRecovered: (() -> Void)?

    init(hotkey: HotkeyChoice, mouseButton: Int = 0) {
        self.keyCode = hotkey.keyCode
        self.flagMask = hotkey.flagMask
        self.usesMouse = hotkey == .mouse
        self.mouseButton = mouseButton >= 2 ? Int64(mouseButton) : nil
    }

    static func hasAccessibilityPermission(prompt: Bool) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// Reads the macOS "Press 🌐 to" setting. Anything other than 0 means the
    /// system will also react to the Fn key.
    static func globeKeyIsFree() -> Bool {
        let value = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?
            .first(where: { $0.key == "AppleFnUsageType" })?.value
        guard let number = value as? NSNumber else {
            // Unset means the system default, which shows the emoji picker.
            return false
        }
        return number.intValue == 0
    }

    @discardableResult
    func start() -> Bool {
        guard eventTap == nil else { return true }

        // flagsChanged carries the hotkey itself. keyDown is here only so Escape
        // can cancel a dictation in flight; every other key code is discarded in
        // the callback without being read further, and nothing is ever logged.
        let mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue)
            | CGEventMask(1 << CGEventType.keyDown.rawValue)
        let context = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(refcon).takeUnretainedValue()
                monitor.handle(type: type, event: event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: context
        ) else {
            Log.error("could not create the event tap — Accessibility is not in effect")
            return false
        }

        eventTap = tap
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        if usesMouse, !startMouseTap(context: context) {
            stop()
            return false
        }

        startHealthChecks()
        Log.info("hotkey listener installed")
        return true
    }

    private func startMouseTap(context: UnsafeMutableRawPointer) -> Bool {
        let mask = CGEventMask(1 << CGEventType.otherMouseDown.rawValue)
            | CGEventMask(1 << CGEventType.otherMouseUp.rawValue)

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(refcon).takeUnretainedValue()
                // Returning nil is what keeps the press away from other apps.
                return monitor.handleMouse(type: type, event: event)
                    ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: context
        ) else {
            Log.error("could not create the mouse button tap")
            return false
        }

        mouseTap = tap
        mouseSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), mouseSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    func stop() {
        stopHealthChecks()
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
        }
        if let mouseSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), mouseSource, .commonModes)
        }
        if let mouseTap {
            CGEvent.tapEnable(tap: mouseTap, enable: false)
        }
        runLoopSource = nil
        eventTap = nil
        mouseSource = nil
        mouseTap = nil
        isDown = false
    }

    /// True when the tap exists and the system still has it enabled.
    var isHealthy: Bool {
        guard let eventTap, CGEvent.tapIsEnabled(tap: eventTap) else { return false }
        if let mouseTap { return CGEvent.tapIsEnabled(tap: mouseTap) }
        return !usesMouse
    }

    /// Returns true when the event is the dictation button and should go no
    /// further.
    private func handleMouse(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let mouseTap { CGEvent.tapEnable(tap: mouseTap, enable: true) }
            Log.warn("mouse button tap was disabled by the system; re-armed it")
            DispatchQueue.main.async { [weak self] in self?.onTapRecovered?() }
            return false
        }
        guard type == .otherMouseDown || type == .otherMouseUp else { return false }

        let button = event.getIntegerValueField(.mouseEventButtonNumber)
        let pressed = type == .otherMouseDown

        if mouseButton == nil {
            // No button chosen yet. The first side button pressed is the one.
            // The wheel is left out: people click it without meaning this.
            guard pressed, button >= 3 else { return false }
            mouseButton = button
            Log.info("mouse button \(button + 1) is now the dictation key")
            DispatchQueue.main.async { [weak self] in
                self?.onMouseButtonChosen?(Int(button))
            }
        }
        guard button == mouseButton else { return false }

        if pressed { mouseStateIsReadable = Self.mouseButtonIsDown(button) }
        deliver(pressed: pressed)
        return true
    }

    /// The hardware state of one mouse button, read below the level where this
    /// tap swallows its events.
    private static func mouseButtonIsDown(_ button: Int64) -> Bool {
        // CGMouseButton names three buttons. The rest exist all the same.
        guard let which = CGMouseButton(rawValue: UInt32(truncatingIfNeeded: button)) else {
            return true
        }
        return CGEventSource.buttonState(.hidSystemState, button: which)
    }

    private func handle(type: CGEventType, event: CGEvent) {
        // The system disables a tap that takes too long or is interrupted;
        // re-arming keeps the hotkey alive without a restart.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
            Log.warn("event tap was disabled by the system; re-armed it")
            DispatchQueue.main.async { [weak self] in self?.onTapRecovered?() }
            return
        }

        if type == .keyDown {
            guard event.getIntegerValueField(.keyboardEventKeycode) == Self.escapeKeyCode else {
                return
            }
            DispatchQueue.main.async { [weak self] in self?.onCancelKey?() }
            return
        }

        guard type == .flagsChanged else { return }
        guard event.getIntegerValueField(.keyboardEventKeycode) == keyCode else { return }

        let pressed = (event.flags.rawValue & flagMask) != 0
        deliver(pressed: pressed)
    }

    private func deliver(pressed: Bool) {
        guard pressed != isDown else { return }
        isDown = pressed

        DispatchQueue.main.async { [weak self] in
            pressed ? self?.onPress?() : self?.onRelease?()
        }
    }

    // MARK: - Health

    /// Two failures this catches, both of which used to end with a dead app and
    /// no indication of it:
    ///
    /// - A tap disabled without the callback being told. Secure-input fields and
    ///   the login window both do this, and a tap that is off simply never fires
    ///   again.
    /// - A key-up that never arrived. Switching Spaces or focusing a password
    ///   field while the key is held eats the release event, and the recorder
    ///   then ran until it hit its ceiling.
    private func startHealthChecks() {
        stopHealthChecks()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.checkHealth()
        }
        RunLoop.main.add(timer, forMode: .common)
        health = timer
    }

    private func stopHealthChecks() {
        health?.invalidate()
        health = nil
    }

    private func checkHealth() {
        guard let eventTap else { return }

        if !CGEvent.tapIsEnabled(tap: eventTap) {
            CGEvent.tapEnable(tap: eventTap, enable: true)
            Log.warn("event tap was found disabled; re-armed it")
            onTapRecovered?()
        }
        if let mouseTap, !CGEvent.tapIsEnabled(tap: mouseTap) {
            CGEvent.tapEnable(tap: mouseTap, enable: true)
            Log.warn("mouse button tap was found disabled; re-armed it")
            onTapRecovered?()
        }

        // Reconcile against the hardware rather than trusting the event stream.
        if isDown, !physicalKeyIsDown {
            Log.warn("missed a key-up for the hotkey; ending the dictation from the watchdog")
            deliver(pressed: false)
        }
    }

    /// Reads the modifier bits straight from the window server, independent of
    /// whether the corresponding event was ever delivered to this process.
    private var physicalKeyIsDown: Bool {
        if usesMouse {
            // Until the hardware reading has been seen to match a real press,
            // believe the events. A wrong "up" here would cut every dictation
            // off after half a second.
            guard let mouseButton, mouseStateIsReadable else { return true }
            return Self.mouseButtonIsDown(mouseButton)
        }
        return CGEventSource.flagsState(.combinedSessionState).rawValue & flagMask != 0
    }

    deinit { stop() }
}
