import Foundation

/// Guards the silence classifier against the calibration mistake that made the
/// app answer real dictation with "Nothing heard".
///
/// The dynamic-range figures below are not invented. They are the `dyn=` values
/// logged by the running app on 2026-08-11, each one from a dictation that
/// whisper decoded into real text. Six of them were discarded by a cutoff of 4.

/// Builds an energy profile with a chosen p95/p15 ratio and absolute peak, which
/// is exactly what the classifier reads.
func profile(dynamicRange: Float, peak: Float) -> AudioAnalysis.Profile {
    // 100 frames rising geometrically from floor to peak, so p15 and p95 land at
    // the intended ratio.
    let floor = peak / dynamicRange
    let count = 100
    let energies = (0..<count).map { index -> Float in
        let t = Float(index) / Float(count - 1)
        return floor * powf(dynamicRange, t)
    }
    return AudioAnalysis.profile(fromEnergies: energies)
}

struct Expectation {
    let name: String
    let dynamicRange: Float
    let peak: Float
    /// May the transcript be discarded outright?
    let expectDefinitelySilent: Bool
    /// May the aggressive phrase blocklist apply?
    let expectLikelySilent: Bool
}

let expectations: [Expectation] = [
    // Every one of these was a real dictation the old build threw away.
    Expectation(name: "real speech, dyn 2.4 (was discarded)",
                dynamicRange: 2.4, peak: 0.05,
                expectDefinitelySilent: false, expectLikelySilent: false),
    Expectation(name: "real speech, dyn 2.5 (was discarded)",
                dynamicRange: 2.5, peak: 0.05,
                expectDefinitelySilent: false, expectLikelySilent: false),
    Expectation(name: "real speech, dyn 2.9 (was discarded)",
                dynamicRange: 2.9, peak: 0.04,
                expectDefinitelySilent: false, expectLikelySilent: false),
    Expectation(name: "real speech, dyn 3.0 (was discarded)",
                dynamicRange: 3.0, peak: 0.06,
                expectDefinitelySilent: false, expectLikelySilent: false),
    Expectation(name: "real speech, dyn 3.1 (was discarded)",
                dynamicRange: 3.1, peak: 0.05,
                expectDefinitelySilent: false, expectLikelySilent: false),
    Expectation(name: "real speech, dyn 3.9 (was discarded)",
                dynamicRange: 3.9, peak: 0.05,
                expectDefinitelySilent: false, expectLikelySilent: false),

    // These two survived the old build, and must keep surviving.
    Expectation(name: "real speech, dyn 4.0",
                dynamicRange: 4.0, peak: 0.05,
                expectDefinitelySilent: false, expectLikelySilent: false),
    Expectation(name: "real speech, dyn 5.8",
                dynamicRange: 5.8, peak: 0.07,
                expectDefinitelySilent: false, expectLikelySilent: false),

    // Quiet speech from a laptop mic held at arm's length. Well below a
    // comfortable level, still nowhere near inaudible.
    Expectation(name: "quiet but audible speech",
                dynamicRange: 3.0, peak: 0.012,
                expectDefinitelySilent: false, expectLikelySilent: false),

    // Stationary noise: a fan, hiss, room tone. Loud enough to clear any
    // threshold drawn from its own level, flat enough to be obvious.
    Expectation(name: "loud room tone",
                dynamicRange: 1.1, peak: 0.03,
                expectDefinitelySilent: false, expectLikelySilent: true),
    Expectation(name: "quiet room tone",
                dynamicRange: 1.2, peak: 0.006,
                expectDefinitelySilent: false, expectLikelySilent: true),

    // Nothing audible at all: a muted or dead microphone. The only case that
    // may throw a transcript away.
    Expectation(name: "muted microphone",
                dynamicRange: 1.05, peak: 0.0008,
                expectDefinitelySilent: true, expectLikelySilent: true),
    Expectation(name: "digital silence",
                dynamicRange: 1.0, peak: 0.00001,
                expectDefinitelySilent: true, expectLikelySilent: true),
]

var passed = 0
var failed = 0

for expectation in expectations {
    let subject = profile(dynamicRange: expectation.dynamicRange, peak: expectation.peak)
    let definitely = subject.isDefinitelySilent
    let likely = subject.isLikelySilent

    let ok = definitely == expectation.expectDefinitelySilent
        && likely == expectation.expectLikelySilent

    if ok {
        passed += 1
        print("  ok   \(expectation.name)")
    } else {
        failed += 1
        print("  FAIL \(expectation.name)")
        print("       dyn \(expectation.dynamicRange), peak \(expectation.peak)")
        print("       definitelySilent: expected \(expectation.expectDefinitelySilent), got \(definitely)")
        print("       likelySilent:     expected \(expectation.expectLikelySilent), got \(likely)")
    }
}

// The invariant the app depends on: anything allowed to discard a transcript
// must also be silent by the weaker measure. If this inverts, the strong signal
// has stopped being the strong one.
for expectation in expectations {
    let subject = profile(dynamicRange: expectation.dynamicRange, peak: expectation.peak)
    if subject.isDefinitelySilent && !subject.isLikelySilent {
        failed += 1
        print("  FAIL \(expectation.name): definitelySilent without likelySilent")
    }
}

// MARK: - Trimming must never eat the speech

/// A clip shaped like a real dictation: a moment of room tone, an utterance with
/// syllable gaps in it, then room tone again.
func syntheticClip(
    leadingSilence: Double, speech: Double, trailingSilence: Double,
    speechPeak: Float, noise: Float
) -> [Float] {
    let rate = Double(AudioAnalysis.sampleRate)
    var samples: [Float] = []

    func appendNoise(seconds: Double) {
        let count = Int(seconds * rate)
        for index in 0..<count {
            // Deterministic, so the test does not depend on a random seed.
            let wobble = sinf(Float(index) * 0.37)
            samples.append(noise * wobble)
        }
    }

    appendNoise(seconds: leadingSilence)

    let count = Int(speech * rate)
    for index in 0..<count {
        let t = Float(index) / Float(rate)
        // 4 Hz syllable envelope over a 150 Hz carrier: gaps between syllables,
        // never a gap long enough to be a sentence boundary.
        let envelope = 0.35 + 0.65 * abs(sinf(t * 4 * .pi))
        samples.append(speechPeak * envelope * sinf(t * 2 * .pi * 150))
    }

    appendNoise(seconds: trailingSilence)
    return samples
}

func checkTrim(
    name: String, leading: Double, speech: Double, trailing: Double,
    speechPeak: Float, noise: Float
) {
    let clip = syntheticClip(
        leadingSilence: leading, speech: speech, trailingSilence: trailing,
        speechPeak: speechPeak, noise: noise)
    let subject = AudioAnalysis.profile(of: clip)
    let trimmed = AudioAnalysis.trimmingSilence(clip, profile: subject)

    let rate = Double(AudioAnalysis.sampleRate)
    let trimmedSeconds = Double(trimmed.count) / rate
    let originalSeconds = Double(clip.count) / rate

    // The speech itself must survive whole. Padding means the result is allowed
    // to be longer than the utterance, never shorter.
    let keptEnough = trimmedSeconds >= speech
    // And it has to actually remove something, or trimming is doing no work.
    let removedSomething = trimmedSeconds < originalSeconds - 0.15

    if keptEnough && removedSomething && !subject.isLikelySilent {
        passed += 1
        print(String(format: "  ok   %@ (%.2fs -> %.2fs)", name, originalSeconds, trimmedSeconds))
    } else {
        failed += 1
        print(String(format: "  FAIL %@ (%.2fs -> %.2fs, speech was %.2fs)",
                     name, originalSeconds, trimmedSeconds, speech))
        print("       kept all speech: \(keptEnough), removed silence: \(removedSomething)")
        print("       classified silent: \(subject.isLikelySilent)")
    }
}

checkTrim(name: "trim keeps a normal utterance whole",
          leading: 0.6, speech: 2.0, trailing: 0.6, speechPeak: 0.25, noise: 0.0006)
checkTrim(name: "trim keeps a quiet utterance whole",
          leading: 0.5, speech: 1.5, trailing: 0.8, speechPeak: 0.02, noise: 0.0005)
checkTrim(name: "trim keeps a short utterance whole",
          leading: 0.4, speech: 0.7, trailing: 0.9, speechPeak: 0.18, noise: 0.0006)

print("\n\(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
