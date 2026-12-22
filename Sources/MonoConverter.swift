import AVFoundation
import Foundation

/// Turns whatever a device delivers into the 16 kHz mono stream whisper expects.
///
/// Channels are averaged here, before the sample rate changes. Left to itself
/// `AVAudioConverter` goes from stereo to mono by keeping the left channel and
/// dropping the right, which would lose anyone a call places to one side.
///
/// One of these belongs to one capture graph. It is built for a sample rate and
/// thrown away with the device, so audio from new hardware can never pass
/// through a converter set up for the old.
final class MonoConverter {
    private let source: AVAudioFormat
    private let target: AVAudioFormat
    private let converter: AVAudioConverter

    init?(sampleRate: Double) {
        guard sampleRate > 0,
              let source = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                channels: 1, interleaved: false),
              let target = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: Double(AudioAnalysis.sampleRate),
                channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source, to: target)
        else { return nil }
        self.source = source
        self.target = target
        self.converter = converter
    }

    func convert(_ mono: [Float]) -> [Float] {
        guard !mono.isEmpty,
              let input = AVAudioPCMBuffer(
                pcmFormat: source, frameCapacity: AVAudioFrameCount(mono.count)),
              let channel = input.floatChannelData?[0]
        else { return [] }
        mono.withUnsafeBufferPointer { samples in
            channel.update(from: samples.baseAddress!, count: samples.count)
        }
        input.frameLength = AVAudioFrameCount(mono.count)

        let ratio = target.sampleRate / source.sampleRate
        let capacity = AVAudioFrameCount(Double(mono.count) * ratio) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
            return []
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
            return input
        }
        guard error == nil, output.frameLength > 0, let result = output.floatChannelData?[0]
        else { return [] }
        return Array(UnsafeBufferPointer(start: result, count: Int(output.frameLength)))
    }

    /// The average of a buffer's channels.
    static func mono(_ buffer: AVAudioPCMBuffer) -> [Float] {
        guard let channels = buffer.floatChannelData else { return [] }
        let frames = Int(buffer.frameLength)
        let count = Int(buffer.format.channelCount)
        guard frames > 0, count > 0 else { return [] }
        // Interleaved audio sits in the first pointer, one sample per channel.
        let interleaved = buffer.format.isInterleaved
        if count == 1 { return Array(UnsafeBufferPointer(start: channels[0], count: frames)) }
        var result = [Float](repeating: 0, count: frames)
        for channel in 0..<count {
            let pointer = interleaved ? channels[0] + channel : channels[channel]
            let stride = interleaved ? count : 1
            for frame in 0..<frames { result[frame] += pointer[frame * stride] }
        }
        let share = 1 / Float(count)
        for frame in 0..<frames { result[frame] *= share }
        return result
    }

    /// The average of the channels in the last buffer of a device's input.
    ///
    /// A device made of an output and a tap lists the output's own streams
    /// first. Headphones with a microphone have one, so on those the first
    /// buffer is the wearer's voice and the last is what the Mac is playing.
    static func lastStream(_ list: UnsafePointer<AudioBufferList>) -> [Float] {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        guard let last = buffers.last, let data = last.mData else { return [] }
        let channels = max(1, Int(last.mNumberChannels))
        let frames = Int(last.mDataByteSize) / MemoryLayout<Float>.size / channels
        guard frames > 0 else { return [] }
        let samples = data.assumingMemoryBound(to: Float.self)
        if channels == 1 { return Array(UnsafeBufferPointer(start: samples, count: frames)) }
        let share = 1 / Float(channels)
        return (0..<frames).map { frame in
            var sum: Float = 0
            for channel in 0..<channels { sum += samples[frame * channels + channel] }
            return sum * share
        }
    }
}
