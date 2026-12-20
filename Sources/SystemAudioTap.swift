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
@available(macOS 14.4, *)
final class SystemAudioTap {
    struct TapError: Error {
        let message: String
    }

    /// 16 kHz mono samples. Called on the tap's own queue.
    var onSamples: (([Float]) -> Void)?

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "murmur.system-audio", qos: .userInitiated)
    private var converter: AVAudioConverter?
    private var sourceFormat: AVAudioFormat?
    private var running = false
    private var deviceListener: AudioObjectPropertyListenerBlock?

    private let target = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: Double(AudioAnalysis.sampleRate),
        channels: 1, interleaved: false)!

    private static var defaultOutputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)

    deinit { stop() }

    func start() throws {
        guard !running else { return }
        try build()
        running = true

        // Plugging in headphones changes the device the aggregate takes its
        // clock from, and a tap built on the old one goes quiet. Rebuild it.
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.rebuild()
        }
        deviceListener = listener
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &Self.defaultOutputAddress, queue, listener)
    }

    func stop() {
        if let listener = deviceListener {
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &Self.defaultOutputAddress, queue,
                listener)
            deviceListener = nil
        }
        running = false
        teardown()
    }

    private func rebuild() {
        guard running else { return }
        Log.info("output device changed; rebuilding the system audio tap")
        teardown()
        do {
            try build()
        } catch let error as TapError {
            Log.warn("system audio tap could not be rebuilt: \(error.message)")
        } catch {
            Log.warn("system audio tap could not be rebuilt: \(error)")
        }
    }

    // MARK: - Building

    private func build() throws {
        // Everything every process plays, mixed down to stereo, and still
        // audible to the user.
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.uuid = UUID()
        description.name = "Murmur meeting notes"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var tap = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(description, &tap), "create the audio tap")
        tapID = tap

        var streamDescription = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var formatAddress = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        try check(
            AudioObjectGetPropertyData(tapID, &formatAddress, 0, nil, &size, &streamDescription),
            "read the tap's format")
        guard let format = AVAudioFormat(streamDescription: &streamDescription),
              let converter = AVAudioConverter(from: format, to: target)
        else {
            throw TapError(message: "The audio tap has a format Murmur cannot convert")
        }
        sourceFormat = format
        self.converter = converter

        let outputUID = try Self.defaultOutputDeviceUID()
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Murmur meeting notes",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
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

        var proc: AudioDeviceIOProcID?
        try check(
            AudioDeviceCreateIOProcIDWithBlock(&proc, aggregateID, queue) {
                [weak self] _, input, _, _, _ in
                self?.process(input)
            },
            "attach to the capture device")
        procID = proc
        try check(AudioDeviceStart(aggregateID, procID), "start capturing")
    }

    private func teardown() {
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
        converter = nil
        sourceFormat = nil
    }

    private func check(_ status: OSStatus, _ what: String) throws {
        guard status == noErr else {
            teardown()
            throw TapError(message: "Could not \(what) (\(status))")
        }
    }

    private static func defaultOutputDeviceUID() throws -> String {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &defaultOutputAddress, 0, nil, &size, &device)
        guard status == noErr, device != kAudioObjectUnknown else {
            throw TapError(message: "There is no audio output device to listen to")
        }

        var uidAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        status = withUnsafeMutablePointer(to: &uid) { pointer in
            AudioObjectGetPropertyData(device, &uidAddress, 0, nil, &size, pointer)
        }
        guard status == noErr, let value = uid?.takeRetainedValue() else {
            throw TapError(message: "Could not identify the audio output device")
        }
        return value as String
    }

    // MARK: - Audio

    private func process(_ input: UnsafePointer<AudioBufferList>) {
        guard let sourceFormat, let converter,
              let buffer = AVAudioPCMBuffer(
                pcmFormat: sourceFormat, bufferListNoCopy: input, deallocator: nil),
              buffer.frameLength > 0
        else { return }

        let ratio = target.sampleRate / sourceFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
            return
        }

        var handed = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if handed {
                status.pointee = .noDataNow
                return nil
            }
            handed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, output.frameLength > 0, let channel = output.floatChannelData?[0]
        else { return }
        onSamples?(Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength))))
    }
}
