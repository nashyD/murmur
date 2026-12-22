import AVFoundation
import CoreAudio
import Foundation

/// Captures what this Mac is playing, as 16 kHz mono samples.
///
/// Built on Core Audio process taps (macOS 14.4 and later), which need only the
/// "System Audio Recording Only" permission. The older route, ScreenCaptureKit,
/// asks for screen recording, and a notetaker has no business seeing the screen.
///
/// A tap on its own produces nothing. It has to be placed in a private aggregate
/// device, and that device's IO callback is where the audio arrives.
///
/// Everything here is confined to `control`. Audio arrives on a queue of its
/// own and touches nothing but the converter it was started with.
@available(macOS 14.4, *)
final class SystemAudioTap {
    struct TapError: Error {
        let message: String
    }

    /// 16 kHz mono samples. Called on an audio queue.
    var onSamples: (([Float]) -> Void)?
    /// Capture is running for the first time. Called on the main queue.
    var onStarted: (() -> Void)?
    /// Capture was lost and could not be brought back, or came back. The text
    /// says why; nil means it is working again. Called on the main queue.
    var onProblem: ((String?) -> Void)?

    private let control = DispatchQueue(label: "murmur.system-audio.control", qos: .userInitiated)
    private let audio = DispatchQueue(label: "murmur.system-audio", qos: .userInitiated)

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var running = false
    private var hasStarted = false
    private var waiting: (work: DispatchWorkItem, at: DispatchTime)?
    private var failures = 0
    private var rebuilds: [Date] = []
    private var listeners: [Listener] = []

    /// What the tap in use was built on. Building one can itself raise change
    /// notices, so a notice only counts when one of these really differs.
    private struct Hardware: Equatable {
        var output: AudioObjectID
        var outputRate: Double
        var tapRate: Double
    }
    private var builtOn: Hardware?

    private struct Listener {
        let object: AudioObjectID
        var address: AudioObjectPropertyAddress
    }

    /// Carries Core Audio's notices to the tap in use.
    ///
    /// A plain C callback, because the block kind cannot be removed from Swift:
    /// each mention of the block makes a new one, and Core Audio keeps the old.
    /// It lives for the life of the app, so a notice already on its way when a
    /// meeting ends has somewhere to land.
    private final class Relay {
        static let shared = Relay()
        private let lock = NSLock()
        private weak var tap: SystemAudioTap?

        func send(to tap: SystemAudioTap?) { lock.lock(); self.tap = tap; lock.unlock() }

        func notice() {
            lock.lock(); let tap = self.tap; lock.unlock()
            tap?.control.async { [weak tap] in tap?.hardwareMayHaveChanged() }
        }
    }

    private static let heard: AudioObjectPropertyListenerProc = { _, _, _, _ in
        Relay.shared.notice()
        return noErr
    }

    deinit { teardown() }

    /// Neither of these waits. The first start ever raises macOS's permission
    /// question, and whoever is asked it needs the rest of the app to be alive.
    func start() {
        control.async {
            guard !self.running else { return }
            self.running = true
            Relay.shared.send(to: self)
            self.rebuild()
        }
    }

    func stop() {
        control.async {
            self.running = false
            self.waiting?.work.cancel()
            self.waiting = nil
            self.teardown()
        }
    }

    /// Builds the tap again on whatever hardware is current. For waking from
    /// sleep, which leaves it attached to a device that has gone, and for a tap
    /// that has stopped delivering.
    func refresh(_ reason: String) {
        control.async { [weak self] in self?.rebuildSoon(reason) }
    }

    // MARK: - Following the hardware

    /// Plugging in headphones raises several changes in a row, and a headset
    /// moving into its call mode changes sample rate a moment later. One
    /// rebuild after they settle covers them all.
    private func rebuildSoon(_ reason: String, after delay: TimeInterval = 0.4) {
        guard running else { return }
        // Hardware that will not settle gets a rest between attempts.
        rebuilds.removeAll { Date().timeIntervalSince($0) > 20 }
        let at = DispatchTime.now() + (rebuilds.count > 4 ? max(5, delay) : delay)
        // A new device is a better reason to try than a retry still ten seconds
        // off, so the sooner of the two wins.
        if let waiting, waiting.at <= at { return }
        waiting?.work.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.running else { return }
            self.waiting = nil
            self.rebuilds.append(Date())
            Log.info("system audio: \(reason); rebuilding the tap")
            self.rebuild()
        }
        waiting = (work, at)
        control.asyncAfter(deadline: at, execute: work)
    }

    private func rebuild() {
        teardown()
        do {
            try build()
            if failures > 0 { report(nil) }
            failures = 0
            if !hasStarted {
                hasStarted = true
                DispatchQueue.main.async { [weak self] in self?.onStarted?() }
            }
        } catch {
            let message = (error as? TapError)?.message ?? "\(error)"
            failures += 1
            Log.warn("system audio tap could not be built: \(message)")
            // Perhaps a device that is still settling. Keep trying for as long
            // as the meeting lasts, and say so once it is more than a hiccup.
            if failures == (hasStarted ? 3 : 2) { report(message) }
            rebuildSoon("trying again", after: min(10, Double(failures)))
        }
    }

    private func report(_ problem: String?) {
        DispatchQueue.main.async { [weak self] in self?.onProblem?(problem) }
    }

    private func hardwareMayHaveChanged() {
        guard running else { return }
        guard let builtOn else {
            rebuildSoon("the hardware changed")
            return
        }
        let output = (try? Self.defaultOutputDevice()) ?? AudioObjectID(kAudioObjectUnknown)
        if output != builtOn.output {
            rebuildSoon("the output device changed")
        } else if Self.sampleRate(of: output) != builtOn.outputRate
            || (try? Self.format(ofTap: tapID))?.mSampleRate != builtOn.tapRate {
            rebuildSoon("the output changed sample rate")
        }
    }

    private func listen(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectAddPropertyListener(object, &address, Self.heard, nil) == noErr
        else { return }
        listeners.append(Listener(object: object, address: address))
    }

    // MARK: - Building

    private func build() throws {
        do {
            try assemble()
        } catch {
            teardown()
            // Even with no working tap, a new output device is worth hearing
            // about: it is the likeliest cure.
            listen(AudioObjectID(kAudioObjectSystemObject),
                   kAudioHardwarePropertyDefaultOutputDevice)
            throw error
        }
    }

    private func assemble() throws {
        // Listening starts before anything is read, so a change in the middle of
        // this is noticed and compared with what was read. The aggregate takes
        // its clock from the output device: a tap built on the old one goes
        // quiet when that changes, and is resampled wrongly when only its rate
        // does. Opening a headset's microphone changes both.
        listen(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice)
        let output = try Self.defaultOutputDevice()
        listen(output, kAudioDevicePropertyNominalSampleRate)
        let outputRate = Self.sampleRate(of: output)

        // Everything every other process plays, mixed to one channel and still
        // audible to the user. Murmur's own chimes are left out.
        let description = CATapDescription(
            monoGlobalTapButExcludeProcesses: Self.ownProcess().map { [$0] } ?? [])
        description.uuid = UUID()
        description.name = "Murmur meeting notes"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var tap = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(description, &tap), "create the audio tap")
        tapID = tap
        listen(tapID, kAudioTapPropertyFormat)

        let format = try Self.format(ofTap: tapID)
        builtOn = Hardware(output: output, outputRate: outputRate, tapRate: format.mSampleRate)
        let isFloat = format.mFormatFlags & kAudioFormatFlagIsFloat != 0
        guard isFloat, format.mBitsPerChannel == 32,
              let converter = MonoConverter(sampleRate: format.mSampleRate)
        else {
            throw TapError(message: "The audio tap has a format Murmur cannot convert")
        }

        let outputUID = try Self.uid(of: output)
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Murmur meeting notes",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: description.uuid.uuidString,
            ]],
        ]
        var device = AudioObjectID(kAudioObjectUnknown)
        try check(
            AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device),
            "create the capture device")
        aggregateID = device

        let deliver = onSamples
        var proc: AudioDeviceIOProcID?
        try check(
            AudioDeviceCreateIOProcIDWithBlock(&proc, aggregateID, audio) { _, input, _, _, _ in
                let samples = converter.convert(MonoConverter.lastStream(input))
                if !samples.isEmpty { deliver?(samples) }
            },
            "attach to the capture device")
        procID = proc
        // Started plainly, without asking Core Audio to wait for something to
        // play first (`TapAutoStart`). Silence then arrives as silence, which is
        // also how a tap that has died can be told from a quiet room.
        try check(AudioDeviceStart(aggregateID, procID), "start capturing")
    }

    private func teardown() {
        for listener in listeners {
            var address = listener.address
            AudioObjectRemovePropertyListener(listener.object, &address, Self.heard, nil)
        }
        listeners.removeAll()
        builtOn = nil
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
        }
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    private func check(_ status: OSStatus, _ what: String) throws {
        guard status == noErr else {
            throw TapError(message: "Could not \(what) (\(status))")
        }
    }

    // MARK: - Asking Core Audio

    /// This process as Core Audio knows it, or nil if it has never made a sound.
    private static func ownProcess() -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var pid = ProcessInfo.processInfo.processIdentifier
        var process = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address,
            UInt32(MemoryLayout<pid_t>.size), &pid, &size, &process)
        return status == noErr && process != kAudioObjectUnknown ? process : nil
    }

    private static func format(ofTap tap: AudioObjectID) throws -> AudioStreamBasicDescription {
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format) == noErr else {
            throw TapError(message: "Could not read the audio tap's format")
        }
        return format
    }

    private static func defaultOutputDevice() throws -> AudioObjectID {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        guard status == noErr, device != kAudioObjectUnknown else {
            throw TapError(message: "There is no audio output device to listen to")
        }
        return device
    }

    private static func sampleRate(of device: AudioObjectID) -> Double {
        var rate: Double = 0
        var size = UInt32(MemoryLayout<Double>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate)
        return status == noErr ? rate : 0
    }

    private static func uid(of device: AudioObjectID) throws -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &uid) { pointer in
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, pointer)
        }
        guard status == noErr, let value = uid?.takeRetainedValue() else {
            throw TapError(message: "Could not identify the audio output device")
        }
        return value as String
    }
}
