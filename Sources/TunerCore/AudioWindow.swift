import Foundation

/// One analysis window ready for pitch detection, plus how many new samples
/// arrived since the previous emitted window (the phase refiner's hop).
public struct AudioAnalysisFrame: Sendable {
    public let samples: [Float]
    public let advanceSamples: Int

    public init(samples: [Float], advanceSamples: Int) {
        self.samples = samples
        self.advanceSamples = advanceSamples
    }
}

/// Ring buffer fed from the audio tap that emits an overlapping window every
/// `hopSize` samples. Called on the realtime audio thread, so writes are bulk
/// copies rather than per-sample modulo indexing.
public final class OverlappingAudioWindow: @unchecked Sendable {
    private let lock = NSLock()
    private let windowSize: Int
    private let hopSize: Int
    private var ring: [Float]
    private var writeIndex = 0
    private var sampleCount = 0
    private var samplesSinceAnalysis = 0

    public init(windowSize: Int = 3_072, hopSize: Int = 1_024) {
        self.windowSize = windowSize
        self.hopSize = hopSize
        ring = [Float](repeating: 0, count: windowSize)
    }

    /// Appends `count` samples and returns a window when one is due. `claim` is
    /// consulted only once a full window and a full hop are available, so a busy
    /// analyzer drops the frame without losing the accumulated advance.
    public func append(_ data: UnsafePointer<Float>, count: Int, claim: () -> Bool) -> AudioAnalysisFrame? {
        lock.lock()
        defer { lock.unlock() }

        let size = windowSize
        ring.withUnsafeMutableBufferPointer { ring in
            let base = ring.baseAddress!
            if count >= size {
                // Only the newest `size` samples survive; they land so that the
                // oldest sits at the new write index, matching a sample-by-sample write.
                let next = (writeIndex + count) % size
                let source = data + (count - size)
                let head = size - next
                (base + next).update(from: source, count: head)
                base.update(from: source + head, count: next)
                writeIndex = next
            } else if count > 0 {
                let head = min(count, size - writeIndex)
                (base + writeIndex).update(from: data, count: head)
                base.update(from: data + head, count: count - head)
                writeIndex = (writeIndex + count) % size
            }
        }
        sampleCount = min(windowSize, sampleCount + count)
        samplesSinceAnalysis += count

        guard sampleCount == windowSize,
              samplesSinceAnalysis >= hopSize,
              claim() else { return nil }

        let advanceSamples = samplesSinceAnalysis
        samplesSinceAnalysis = 0
        let start = writeIndex
        let window = ring.withUnsafeBufferPointer { ring in
            [Float](unsafeUninitializedCapacity: size) { buffer, initialized in
                let source = ring.baseAddress!
                let destination = buffer.baseAddress!
                let head = size - start
                destination.initialize(from: source + start, count: head)
                (destination + head).initialize(from: source, count: start)
                initialized = size
            }
        }
        return AudioAnalysisFrame(samples: window, advanceSamples: advanceSamples)
    }

    public func reset() {
        lock.lock()
        ring.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
        writeIndex = 0
        sampleCount = 0
        samplesSinceAnalysis = 0
        lock.unlock()
    }
}

/// Root-mean-square level of a non-empty window. Squares in Float and sums in
/// Double in index order so the result matches the tracker's calibrated levels.
public func windowRMS(_ samples: [Float]) -> Double {
    let sum = samples.withUnsafeBufferPointer { buffer in
        var total = 0.0
        for sample in buffer {
            total += Double(sample * sample)
        }
        return total
    }
    return sqrt(sum / Double(samples.count))
}
