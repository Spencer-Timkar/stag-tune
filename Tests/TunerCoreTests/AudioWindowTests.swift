import Foundation
import XCTest
@testable import TunerCore

final class AudioWindowTests: XCTestCase {
    func testBulkCopyWindowMatchesSampleBySampleRing() {
        let sizes = [0, 1, 512, 1_024, 1_500, 3_072, 4_800, 8_192]
        for seed: UInt64 in [1, 7, 42, 2_024] {
            var random = SplitMix64(state: seed)
            let window = OverlappingAudioWindow()
            let reference = ReferenceAudioWindow()
            var emitted = 0
            for step in 0..<400 {
                if random.next() % 37 == 0 {
                    window.reset()
                    reference.reset()
                }
                let count = sizes[Int(random.next() % UInt64(sizes.count))]
                let input = (0..<count).map { _ in Float(bitPattern: UInt32(truncatingIfNeeded: random.next() >> 32)) }
                let grant = random.next() % 4 != 0
                var claims = (new: 0, old: 0)
                let frame = input.withUnsafeBufferPointer { buffer in
                    window.append(buffer.baseAddress ?? UnsafePointer(bitPattern: 1)!, count: count) {
                        claims.new += 1
                        return grant
                    }
                }
                let expected = input.withUnsafeBufferPointer { buffer in
                    reference.append(buffer.baseAddress ?? UnsafePointer(bitPattern: 1)!, count: count) {
                        claims.old += 1
                        return grant
                    }
                }
                XCTAssertEqual(claims.new, claims.old, "seed \(seed) step \(step)")
                XCTAssertEqual(frame == nil, expected == nil, "seed \(seed) step \(step)")
                guard let frame, let expected else { continue }
                emitted += 1
                XCTAssertEqual(frame.advanceSamples, expected.advanceSamples)
                XCTAssertEqual(frame.samples.map(\.bitPattern), expected.samples.map(\.bitPattern))
            }
            XCTAssertGreaterThan(emitted, 50)
        }
    }

    func testWindowRMSMatchesReduceBitForBit() {
        var random = SplitMix64(state: 99)
        let inputs: [[Float]] = [
            [0],
            [1e-20, -3.5, 0.25],
            (0..<3_072).map { Float(sin(Double($0) * 0.0627)) * 0.3 },
            (0..<3_072).map { _ in Float(Int64(bitPattern: random.next() % 2_000_001) - 1_000_000) * 1e-6 },
            (0..<4_097).map { _ in Float(bitPattern: UInt32(truncatingIfNeeded: random.next()) & 0x3FFF_FFFF) }
        ]
        for samples in inputs {
            let expected = sqrt(samples.reduce(0.0) { $0 + Double($1 * $1) } / Double(samples.count))
            XCTAssertEqual(windowRMS(samples).bitPattern, expected.bitPattern)
        }
    }
}

private struct SplitMix64 {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE5_E4B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// The original per-sample ring buffer, kept verbatim as the behavioral reference.
private final class ReferenceAudioWindow {
    private let lock = NSLock()
    private let windowSize: Int
    private let hopSize: Int
    private var ring: [Float]
    private var writeIndex = 0
    private var sampleCount = 0
    private var samplesSinceAnalysis = 0

    init(windowSize: Int = 3_072, hopSize: Int = 1_024) {
        self.windowSize = windowSize
        self.hopSize = hopSize
        ring = [Float](repeating: 0, count: windowSize)
    }

    func append(_ data: UnsafePointer<Float>, count: Int, claim: () -> Bool) -> AudioAnalysisFrame? {
        lock.lock()
        defer { lock.unlock() }

        for index in 0..<count {
            ring[writeIndex] = data[index]
            writeIndex = (writeIndex + 1) % windowSize
        }
        sampleCount = min(windowSize, sampleCount + count)
        samplesSinceAnalysis += count

        guard sampleCount == windowSize,
              samplesSinceAnalysis >= hopSize,
              claim() else { return nil }

        let advanceSamples = samplesSinceAnalysis
        samplesSinceAnalysis = 0
        var window = [Float](repeating: 0, count: windowSize)
        for index in 0..<windowSize {
            window[index] = ring[(writeIndex + index) % windowSize]
        }
        return AudioAnalysisFrame(samples: window, advanceSamples: advanceSamples)
    }

    func reset() {
        lock.lock()
        ring.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
        writeIndex = 0
        sampleCount = 0
        samplesSinceAnalysis = 0
        lock.unlock()
    }
}
