import XCTest
@testable import TunerCore

// Frozen pre-optimization reference: verbatim copies of PitchDetector.detect and
// PhasePitchRefiner from before the analysis path was optimized, with only the
// type names changed. Production must match these bit for bit. Do not edit
// them, including to follow later production changes; they are the contract.

private struct ReferencePhasePitchRefiner {
    private var previousPhase: Double?
    private var previousReferenceFrequency: Double?

    public init() {}

    public mutating func reset() {
        previousPhase = nil
        previousReferenceFrequency = nil
    }

    public mutating func refine(
        observation: PitchObservation,
        samples: [Float],
        sampleRate: Double,
        advanceSamples: Int
    ) -> PitchObservation {
        guard samples.count >= 1_024, sampleRate > 0, advanceSamples > 0 else {
            reset()
            return observation
        }

        let midi = (69 + 12 * log2(observation.frequency / 440)).rounded()
        let referenceFrequency = 440 * pow(2, (midi - 69) / 12)
        let phase = fundamentalPhase(
            samples: samples,
            sampleRate: sampleRate,
            referenceFrequency: referenceFrequency
        )

        defer {
            previousPhase = phase
            previousReferenceFrequency = referenceFrequency
        }

        guard let previousPhase,
              let previousReferenceFrequency,
              abs(previousReferenceFrequency - referenceFrequency) < 0.01 else {
            return observation
        }

        let twoPi = 2 * Double.pi
        let wrappedAdvance = phase - previousPhase
        let expectedAdvance = twoPi * observation.frequency * Double(advanceSamples) / sampleRate
        let cycleCount = ((expectedAdvance - wrappedAdvance) / twoPi).rounded()
        let unwrappedAdvance = wrappedAdvance + cycleCount * twoPi
        let phaseFrequency = unwrappedAdvance * sampleRate / (twoPi * Double(advanceSamples))

        // Phase is only a refinement. If the fundamental coefficient is briefly
        // contaminated by an attack or room noise, retain the robust YIN result.
        guard phaseFrequency.isFinite,
              abs(phaseFrequency - observation.frequency) <= max(2.5, observation.frequency * 0.025) else {
            return observation
        }

        return PitchObservation(
            frequency: phaseFrequency,
            confidence: observation.confidence,
            amplitude: observation.amplitude
        )
    }

    private func fundamentalPhase(
        samples: [Float],
        sampleRate: Double,
        referenceFrequency: Double
    ) -> Double {
        let count = samples.count
        let step = 2 * Double.pi * referenceFrequency / sampleRate
        let stepCosine = cos(step)
        let stepSine = sin(step)
        var oscillatorCosine = 1.0
        var oscillatorSine = 0.0
        var real = 0.0
        var imaginary = 0.0

        for index in 0..<count {
            let window = 0.5 - 0.5 * cos(2 * Double.pi * Double(index) / Double(count - 1))
            let sample = Double(samples[index]) * window
            real += sample * oscillatorCosine
            imaginary -= sample * oscillatorSine

            let nextCosine = oscillatorCosine * stepCosine - oscillatorSine * stepSine
            oscillatorSine = oscillatorSine * stepCosine + oscillatorCosine * stepSine
            oscillatorCosine = nextCosine
        }
        return atan2(imaginary, real)
    }
}

private struct ReferencePitchDetector {
    public var minimumFrequency: Double
    public var maximumFrequency: Double
    public var silenceThreshold: Double
    public var yinThreshold: Double

    public init(
        minimumFrequency: Double = 45,
        maximumFrequency: Double = 2_000,
        silenceThreshold: Double = 0.006,
        yinThreshold: Double = 0.16
    ) {
        self.minimumFrequency = minimumFrequency
        self.maximumFrequency = maximumFrequency
        self.silenceThreshold = silenceThreshold
        self.yinThreshold = yinThreshold
    }

    public func detect(samples input: [Float], sampleRate: Double) -> PitchObservation? {
        guard input.count >= 1_024, sampleRate > 0 else { return nil }

        // A box-filtered 4:1 decimation keeps the musical range while reducing the
        // quadratic YIN workload by roughly 16x. This matters in unoptimized debug
        // builds and prevents microphone buffers from queuing behind analysis.
        let factor = 4
        let reducedCount = input.count / factor
        var samples = [Float]()
        samples.reserveCapacity(reducedCount)
        for index in 0..<reducedCount {
            let start = index * factor
            let average = (input[start] + input[start + 1] + input[start + 2] + input[start + 3]) / Float(factor)
            samples.append(average)
        }
        let effectiveSampleRate = sampleRate / Double(factor)
        let mean = samples.reduce(0.0) { $0 + Double($1) } / Double(samples.count)
        samples = samples.map { Float(Double($0) - mean) }
        // Pre-emphasis reduces fan/handling rumble relative to string partials.
        // Keep RMS on the unweighted signal so quiet-note sensitivity is unchanged.
        // A gentle low-pass limits the extra weight given to pick transients and
        // sharp upper partials. Both coefficients follow the actual sample rate.
        let rms = sqrt(samples.reduce(0.0) { $0 + Double($1 * $1) } / Double(samples.count))
        let original = samples
        let emphasis = Float(exp(-2 * Double.pi * 80 / effectiveSampleRate))
        let lowPass = Float(exp(-2 * Double.pi * 1_200 / effectiveSampleRate))
        var filtered = (1 - emphasis) * original[0]
        samples[0] = filtered
        for index in 1..<samples.count {
            let emphasized = original[index] - emphasis * original[index - 1]
            filtered = lowPass * filtered + (1 - lowPass) * emphasized
            samples[index] = filtered
        }
        guard rms >= silenceThreshold else { return nil }

        let minimumLag = max(2, Int(effectiveSampleRate / maximumFrequency))
        let maximumLag = min(samples.count / 2, Int(effectiveSampleRate / minimumFrequency))
        guard maximumLag > minimumLag else { return nil }

        var difference = [Double](repeating: 0, count: maximumLag + 1)
        // Every lag contributes to cumulative normalization. Use equal-sized
        // comparisons so longer periods do not win merely by comparing less audio.
        for lag in 1...maximumLag {
            var sum = 0.0
            let limit = samples.count - maximumLag
            for index in 0..<limit {
                let delta = Double(samples[index] - samples[index + lag])
                sum += delta * delta
            }
            difference[lag] = sum
        }

        var normalized = [Double](repeating: 1, count: maximumLag + 1)
        var runningSum = 0.0
        if maximumLag >= 1 {
            for lag in 1...maximumLag {
                runningSum += difference[lag]
                normalized[lag] = runningSum == 0 ? 1 : difference[lag] * Double(lag) / runningSum
            }
        }

        var candidate: Int?
        if minimumLag <= maximumLag {
            for lag in minimumLag...maximumLag where normalized[lag] < yinThreshold {
                var valley = lag
                while valley + 1 <= maximumLag && normalized[valley + 1] < normalized[valley] {
                    valley += 1
                }
                candidate = valley
                break
            }
        }

        if candidate == nil {
            candidate = (minimumLag...maximumLag).min { normalized[$0] < normalized[$1] }
        }
        guard let initialLag = candidate, normalized[initialLag] < 0.45 else { return nil }

        // A quiet guitar fundamental can miss the first YIN threshold while a
        // longer repeated period crosses it. The B string is especially prone to
        // being reported as low E because three B periods are almost exactly one
        // E2 period. Check short-period divisors before accepting that kind of
        // subharmonic, but require a clearly periodic divisor so real bass notes
        // are not promoted to one of their upper harmonics.
        var lag = initialLag
        for divisor in stride(from: 4, through: 2, by: -1) {
            let approximate = initialLag / divisor
            guard approximate >= minimumLag else { continue }
            let lower = max(minimumLag, approximate - 2)
            let upper = min(maximumLag, approximate + 2)
            guard lower <= upper,
                  let divisorLag = (lower...upper).min(by: { normalized[$0] < normalized[$1] }) else { continue }
            let divisorScore = normalized[divisorLag]
            if divisorScore < 0.28,
               divisorScore <= normalized[initialLag] + 0.14 {
                lag = divisorLag
                break
            }
        }

        let refinedLag: Double
        if lag > minimumLag && lag < maximumLag {
            let left = normalized[lag - 1]
            let center = normalized[lag]
            let right = normalized[lag + 1]
            let denominator = left - (2 * center) + right
            refinedLag = abs(denominator) > 0.000_001
                ? Double(lag) + 0.5 * (left - right) / denominator
                : Double(lag)
        } else {
            refinedLag = Double(lag)
        }

        let frequency = effectiveSampleRate / refinedLag
        guard frequency >= minimumFrequency, frequency <= maximumFrequency else { return nil }
        return PitchObservation(
            frequency: frequency,
            confidence: max(0, min(1, 1 - normalized[lag])),
            amplitude: rms
        )
    }
}

final class DetectorEquivalenceTests: XCTestCase {
    private struct Generator {
        private var state: UInt64

        init(seed: UInt64) { state = seed }

        mutating func next() -> Float {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(Int64(bitPattern: state >> 11) % 2_000_001 - 1_000_000) / 1_000_000
        }
    }

    private enum Kind: CaseIterable {
        case sine, harmonics, rumble, noise, zeros, dcOffset
    }

    private struct Case {
        let kind: Kind
        let frequency: Double
        let amplitude: Float
        let sampleRate: Double
        let count: Int
        let parameterSet: Int

        var name: String {
            "\(kind) f=\(frequency) a=\(amplitude) sr=\(sampleRate) n=\(count) params=\(parameterSet)"
        }
    }

    private static let detectorParameters: [(PitchDetector, ReferencePitchDetector)] = [
        (PitchDetector(), ReferencePitchDetector()),
        (PitchDetector(silenceThreshold: 0.00075), ReferencePitchDetector(silenceThreshold: 0.00075)),
        (PitchDetector(yinThreshold: 0.14), ReferencePitchDetector(yinThreshold: 0.14))
    ]

    private static func signal(_ testCase: Case, seed: UInt64) -> [Float] {
        var generator = Generator(seed: seed)
        let rate = testCase.sampleRate
        let amplitude = testCase.amplitude
        return (0..<testCase.count).map { index in
            let time = Double(index) / rate
            let tone = Float(sin(2 * Double.pi * testCase.frequency * time))
            switch testCase.kind {
            case .sine:
                return amplitude * tone
            case .harmonics:
                let second = Float(sin(2 * Double.pi * testCase.frequency * 2.003 * time))
                let third = Float(sin(2 * Double.pi * testCase.frequency * 3.01 * time))
                return amplitude * (0.45 * tone + 0.35 * second + 0.2 * third)
            case .rumble:
                let rumble = Float(0.008 * sin(2 * Double.pi * 78 * time))
                return amplitude * tone + rumble + 0.002 * generator.next()
            case .noise:
                return amplitude * generator.next()
            case .zeros:
                return 0
            case .dcOffset:
                return 0.1 + amplitude * tone
            }
        }
    }

    private static func corpus() -> [Case] {
        let rates = [44_100.0, 48_000.0]
        let lengths = [1_024, 1_027, 3_072, 4_096, 8_192]
        let amplitudes: [Float] = [0.0003, 0.0016, 0.004, 0.05, 0.5]
        let logSpaced = (0..<30).map { 45 * pow(2_000.0 / 45, Double($0) / 29) }
        let frequencies = logSpaced + [82.4069, 246.9417, 1_975.5]
        var cases: [Case] = []
        var rotation = 0
        // Vary rate, length and parameters across cases instead of a full cross
        // product so coverage stays broad while Debug runtime stays short.
        for frequency in frequencies {
            for kind in [Kind.sine, .harmonics, .rumble] {
                for amplitude in amplitudes {
                    cases.append(Case(
                        kind: kind, frequency: frequency, amplitude: amplitude,
                        sampleRate: rates[rotation % 2],
                        count: lengths[(rotation / 2) % lengths.count],
                        parameterSet: (rotation / 3) % detectorParameters.count
                    ))
                    rotation += 1
                }
            }
        }
        for rate in rates {
            for (lengthIndex, count) in lengths.enumerated() {
                let parameterSet = lengthIndex % detectorParameters.count
                for amplitude in amplitudes {
                    cases.append(Case(kind: .noise, frequency: 0, amplitude: amplitude,
                                      sampleRate: rate, count: count, parameterSet: parameterSet))
                }
                cases.append(Case(kind: .zeros, frequency: 0, amplitude: 0,
                                  sampleRate: rate, count: count, parameterSet: parameterSet))
                for (index, frequency) in [82.4069, 246.9417, 440.0].enumerated() {
                    cases.append(Case(kind: .dcOffset, frequency: frequency, amplitude: amplitudes[index + 1],
                                      sampleRate: rate, count: count, parameterSet: parameterSet))
                }
            }
        }
        return cases
    }

    private func assertBitEqual(
        _ actual: PitchObservation?, _ expected: PitchObservation?, _ name: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        switch (actual, expected) {
        case (nil, nil):
            return
        case let (actual?, expected?):
            XCTAssertEqual(actual.frequency.bitPattern, expected.frequency.bitPattern,
                           "frequency \(actual.frequency) vs \(expected.frequency): \(name)", file: file, line: line)
            XCTAssertEqual(actual.confidence.bitPattern, expected.confidence.bitPattern,
                           "confidence \(actual.confidence) vs \(expected.confidence): \(name)", file: file, line: line)
            XCTAssertEqual(actual.amplitude.bitPattern, expected.amplitude.bitPattern,
                           "amplitude \(actual.amplitude) vs \(expected.amplitude): \(name)", file: file, line: line)
        default:
            XCTFail("\(String(describing: actual)) vs reference \(String(describing: expected)): \(name)",
                    file: file, line: line)
        }
    }

    func testDetectorMatchesReferenceBitForBit() {
        let cases = Self.corpus()
        var detected = 0
        for (index, testCase) in cases.enumerated() {
            let samples = Self.signal(testCase, seed: UInt64(index) &+ 0x5EED)
            let (detector, reference) = Self.detectorParameters[testCase.parameterSet]
            let expected = reference.detect(samples: samples, sampleRate: testCase.sampleRate)
            if expected != nil { detected += 1 }
            assertBitEqual(detector.detect(samples: samples, sampleRate: testCase.sampleRate),
                           expected, testCase.name)
        }
        // Guard against a corpus that silently stops exercising the pitch path.
        XCTAssertGreaterThan(detected, cases.count / 3)
        XCTAssertLessThan(detected, cases.count)
    }

    func testRefinerSequenceMatchesReferenceBitForBit() {
        struct Segment {
            let frequency: Double
            let sampleRate: Double
            let window: Int
            let hop: Int
            let resetFirst: Bool
        }
        let segments = [
            Segment(frequency: 110, sampleRate: 48_000, window: 3_072, hop: 1_024, resetFirst: false),
            Segment(frequency: 146.8324, sampleRate: 48_000, window: 3_072, hop: 2_048, resetFirst: false),
            Segment(frequency: 146.8324, sampleRate: 44_100, window: 3_072, hop: 1_024, resetFirst: false),
            Segment(frequency: 329.6276, sampleRate: 44_100, window: 4_096, hop: 4_800, resetFirst: false),
            Segment(frequency: 329.6276, sampleRate: 48_000, window: 4_096, hop: 1_024, resetFirst: true),
            Segment(frequency: 82.4069, sampleRate: 48_000, window: 3_072, hop: 2_048, resetFirst: false)
        ]
        let detector = PitchDetector(silenceThreshold: 0.00075, yinThreshold: 0.14)
        var refiner = PhasePitchRefiner()
        var reference = ReferencePhasePitchRefiner()
        var refined = 0
        for (segmentIndex, segment) in segments.enumerated() {
            if segment.resetFirst {
                refiner.reset()
                reference.reset()
            }
            var generator = Generator(seed: UInt64(segmentIndex) &+ 77)
            // Slight vibrato keeps the phase path from seeing an ideal tone.
            let signal: [Float] = (0..<20_000).map { index in
                let time = Double(index) / segment.sampleRate
                let phase = 2 * Double.pi * segment.frequency * time + 0.02 * sin(2 * Double.pi * 5 * time)
                return Float(0.2 * sin(phase)) + 0.004 * generator.next()
            }
            for start in stride(from: 0, through: signal.count - segment.window, by: segment.hop) {
                let window = Array(signal[start..<start + segment.window])
                let name = "segment \(segmentIndex) start \(start)"
                guard let observation = detector.detect(samples: window, sampleRate: segment.sampleRate) else {
                    continue
                }
                let actual = refiner.refine(observation: observation, samples: window,
                                            sampleRate: segment.sampleRate, advanceSamples: segment.hop)
                let expected = reference.refine(observation: observation, samples: window,
                                                sampleRate: segment.sampleRate, advanceSamples: segment.hop)
                if expected != observation { refined += 1 }
                assertBitEqual(actual, expected, name)
            }
        }
        // The phase path must actually replace observations, not only pass them through.
        XCTAssertGreaterThan(refined, 10)
    }

    /// Opt-in replay: decode the supplied recording to mono 48 kHz Float32 PCM
    /// and set TUNER_RECORDING_PCM to its path. Personal audio stays outside Git.
    func testProvidedRecordingMatchesReferenceBitForBit() throws {
        guard let path = ProcessInfo.processInfo.environment["TUNER_RECORDING_PCM"] else {
            throw XCTSkip("Set TUNER_RECORDING_PCM to run the recording equivalence check")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let sampleRate = 48_000.0
        let hop = 1_024
        let detector = PitchDetector(silenceThreshold: 0.00075, yinThreshold: 0.14)
        let referenceDetector = ReferencePitchDetector(silenceThreshold: 0.00075, yinThreshold: 0.14)
        var refiner = PhasePitchRefiner()
        var reference = ReferencePhasePitchRefiner()
        guard samples.count >= 3_072 else { return }
        for start in stride(from: 0, through: samples.count - 3_072, by: hop) {
            let window = Array(samples[start..<start + 3_072])
            let name = "recording offset \(start)"
            let actual = detector.detect(samples: window, sampleRate: sampleRate)
            let expected = referenceDetector.detect(samples: window, sampleRate: sampleRate)
            assertBitEqual(actual, expected, name)
            guard let expected else {
                refiner.reset()
                reference.reset()
                continue
            }
            assertBitEqual(
                refiner.refine(observation: expected, samples: window, sampleRate: sampleRate, advanceSamples: hop),
                reference.refine(observation: expected, samples: window, sampleRate: sampleRate, advanceSamples: hop),
                name
            )
        }
    }
}
