import AVFoundation
import Foundation
import Observation
import TunerCore
import UIKit

private final class AnalysisGate: @unchecked Sendable {
    private let lock = NSLock()
    private var busy = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !busy else { return false }
        busy = true
        return true
    }

    func release() {
        lock.lock()
        busy = false
        lock.unlock()
    }
}

private final class PitchAnalysisPipeline: @unchecked Sendable {
    private let lock = NSLock()
    private let detector = PitchDetector(silenceThreshold: 0.00075)
    private var refiner = PhasePitchRefiner()
    #if DEBUG
    private var diagnosticFrameCount = 0
    private let diagnosticsEnabled = ProcessInfo.processInfo.environment["TUNER_DIAGNOSTICS"] == "1"
    #endif

    func analyze(frame: AudioAnalysisFrame, sampleRate: Double) -> PitchObservation? {
        lock.lock()
        defer { lock.unlock() }
        #if DEBUG
        if diagnosticsEnabled, diagnosticFrameCount < 12 {
            print("Tuner input: rate=\(sampleRate) advance=\(frame.advanceSamples) window=\(frame.samples.count)")
            diagnosticFrameCount += 1
        }
        #endif
        guard let observation = detector.detect(samples: frame.samples, sampleRate: sampleRate) else {
            refiner.reset()
            return nil
        }
        return refiner.refine(
            observation: observation,
            samples: frame.samples,
            sampleRate: sampleRate,
            advanceSamples: frame.advanceSamples
        )
    }

    func reset() {
        lock.lock()
        refiner.reset()
        lock.unlock()
    }
}

/// The displayed reading. Each property is observed on its own, so a new pitch
/// only invalidates the views that read it — the pitch wheel, the meter, and the
/// readouts — instead of the entire screen at the hop rate.
@Observable
@MainActor
final class TunerEngine {
    private(set) var frequency: Double?
    private(set) var cents: Double?
    private(set) var midiNote: Int?
    private(set) var status = "Play a note"
    private(set) var isTuned = false
    private(set) var microphoneDenied = false
    /// The microphone is running, so silence means nothing is being picked up.
    private(set) var isListening = false
    /// A note has reached the screen since the app opened.
    private(set) var hasHeardNote = false

    @ObservationIgnored var configuration = TunerConfiguration()

    @ObservationIgnored private var audioEngine: AVAudioEngine?
    @ObservationIgnored private let sessionQueue = DispatchQueue(label: "tuner.audio-session", qos: .userInitiated)
    // Shared with the audio tap and the detection queue, so they are nonisolated
    // and kept out of observation: the registrar must not be touched off the
    // main actor.
    @ObservationIgnored private nonisolated let detectorQueue = DispatchQueue(
        label: "tuner.pitch-detection", qos: .userInitiated
    )
    @ObservationIgnored private nonisolated let analysisGate = AnalysisGate()
    @ObservationIgnored private nonisolated let audioWindow = OverlappingAudioWindow()
    @ObservationIgnored private nonisolated let pitchPipeline = PitchAnalysisPipeline()
    @ObservationIgnored private var tracker = PitchTracker()
    @ObservationIgnored private var analysisGeneration = 0
    #if DEBUG
    @ObservationIgnored private var lastDiagnosticTime = 0.0
    @ObservationIgnored private let diagnosticsEnabled = ProcessInfo.processInfo.environment["TUNER_DIAGNOSTICS"] == "1"
    #endif
    @ObservationIgnored private var hapticSent = false
    @ObservationIgnored private var hapticTask: Task<Void, Never>?
    @ObservationIgnored private lazy var lockHaptic = UIImpactFeedbackGenerator(style: .medium)
    @ObservationIgnored private var fadeTimer: Timer?
    @ObservationIgnored private var notificationTokens: [NSObjectProtocol] = []
    @ObservationIgnored private var isStarting = false
    @ObservationIgnored private var shouldBeRunning = false
    @ObservationIgnored private var inputTapInstalled = false
    @ObservationIgnored private var activeInputNode: AVAudioInputNode?

    init() {
        let center = NotificationCenter.default
        notificationTokens.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor [weak self] in self?.handleInterruption(notification) }
        })
        notificationTokens.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor [weak self] in self?.handleRouteChange(notification) }
        })
    }

    deinit {
        notificationTokens.forEach { NotificationCenter.default.removeObserver($0) }
    }

    func start() {
        shouldBeRunning = true
        #if targetEnvironment(simulator)
        shouldBeRunning = false
        // CoreSimulator's inputNode can abort with an audio RPC deadlock even
        // when AVAudioSession reports an input. Do not initialize simulator I/O.
        clearReading(status: "Use iPhone for microphone")
        return
        #else
        guard !isStarting, audioEngine?.isRunning != true else { return }
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            configureAndStartAudio()
            return
        case .denied:
            clearReading(status: "Microphone is off", denied: true)
            return
        case .undetermined:
            break
        @unknown default:
            return
        }
        isStarting = true
        let generation = analysisGeneration
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            Task { @MainActor in
                guard let self, self.analysisGeneration == generation else { return }
                self.isStarting = false
                guard self.shouldBeRunning else { return }
                if granted { self.configureAndStartAudio() }
                else { self.clearReading(status: "Microphone is off", denied: true) }
            }
        }
        #endif
    }

    func stop() {
        shouldBeRunning = false
        isStarting = false
        isListening = false
        analysisGeneration += 1
        fadeTimer?.invalidate()
        hapticTask?.cancel()
        removeInputTapIfNeeded()
        audioEngine?.stop()
        #if !targetEnvironment(simulator)
        sessionQueue.async {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        #endif
    }

    /// Applies new settings. Options that only change what is drawn take effect on
    /// the next frame, and the reading is left alone, so a note being held is not
    /// interrupted by touching a display preference. Only the reference pitch
    /// moves the mapping from frequency to note, so only it needs the current
    /// reading re-expressed — and even then the note itself is unchanged.
    func update(configuration: TunerConfiguration) {
        guard configuration != self.configuration else { return }
        let referencePitchChanged = configuration.referencePitch != self.configuration.referencePitch
        self.configuration = configuration
        guard referencePitchChanged else { return }
        tracker.retune(referencePitch: configuration.referencePitch)
        // The phase refiner's history is expressed against the old reference.
        pitchPipeline.reset()
        hapticTask?.cancel()
        hapticSent = false
    }

    private func configureAndStartAudio() {
        guard shouldBeRunning, !isStarting, audioEngine?.isRunning != true else { return }
        isStarting = true
        isListening = false
        analysisGeneration += 1
        let generation = analysisGeneration
        // Session activation can block on the hardware route. Serialize it with
        // deactivation, but keep engine ownership and the tap lifecycle on MainActor.
        sessionQueue.async { [weak self] in
            let ready = Self.activateSession()
            Task { @MainActor [weak self] in
                guard let self, self.shouldBeRunning, self.analysisGeneration == generation else { return }
                self.isStarting = false
                guard ready else {
                    self.status = "Audio unavailable"
                    return
                }
                self.startEngine(generation: generation)
            }
        }
    }

    private nonisolated static func activateSession() -> Bool {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement)
            try session.setPreferredSampleRate(48_000)
            try session.setPreferredIOBufferDuration(0.02)
            try session.setActive(true)
            if let builtInMicrophone = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                try? session.setPreferredInput(builtInMicrophone)
            }
            return true
        } catch {
            return false
        }
    }

    private func startEngine(generation: Int) {
        do {
            let session = AVAudioSession.sharedInstance()

            // Validate the device route before constructing its input node.
            guard session.availableInputs?.isEmpty == false else {
                status = "No microphone available"
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
                return
            }

            removeInputTapIfNeeded()
            let audioEngine = self.audioEngine ?? AVAudioEngine()
            self.audioEngine = audioEngine
            let input = audioEngine.inputNode
            activeInputNode = input
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                status = "No microphone available"
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
                return
            }
            audioWindow.reset()
            pitchPipeline.reset()
            clearReading()
            input.installTap(onBus: 0, bufferSize: 1_024, format: format) { [weak self] buffer, _ in
                guard let self,
                      let data = buffer.floatChannelData?[0],
                      let frame = self.audioWindow.append(
                        data,
                        count: Int(buffer.frameLength),
                        claim: self.analysisGate.claim
                      ) else { return }
                let observationTime = ProcessInfo.processInfo.systemUptime
                let rate = format.sampleRate
                self.detectorQueue.async { [weak self] in
                    guard let self else { return }
                    let result = self.pitchPipeline.analyze(frame: frame, sampleRate: rate)
                    // Module-qualified: the local constant shadows the function name.
                    let windowRMS = TunerCore.windowRMS(frame.samples)
                    self.analysisGate.release()
                    Task { @MainActor [weak self] in
                        guard let self, self.shouldBeRunning,
                              self.analysisGeneration == generation else { return }
                        self.consume(result, windowRMS: windowRMS, observationTime: observationTime)
                    }
                }
            }
            inputTapInstalled = true
            audioEngine.prepare()
            try audioEngine.start()
            isListening = true
            startFadeTimer()
        } catch {
            removeInputTapIfNeeded()
            audioEngine?.stop()
            status = "Audio unavailable"
        }
    }

    private func removeInputTapIfNeeded() {
        guard inputTapInstalled else { return }
        activeInputNode?.removeTap(onBus: 0)
        inputTapInstalled = false
        activeInputNode = nil
    }

    
    private func consume(_ observation: PitchObservation?, windowRMS: Double, observationTime: Double) {
        #if DEBUG
        defer {
            if diagnosticsEnabled, observationTime - lastDiagnosticTime >= 0.5 {
                print("Tuner tracking: rms=\(windowRMS) rawHz=\(observation?.frequency ?? 0) confidence=\(observation?.confidence ?? 0) displayedHz=\(frequency ?? 0)")
                lastDiagnosticTime = observationTime
            }
        }
        #endif
        // Only the smoothed note is needed here: the tracker has already applied
        // the confidence and amplitude gates that decide what reaches the screen.
        guard tracker.consume(
            observation, windowRMS: windowRMS, time: observationTime,
            referencePitch: configuration.referencePitch
        ) != nil, let smoothedMIDINote = tracker.smoothedMIDINote else { return }

        let nearestNote = Int(smoothedMIDINote.rounded())
        let deviation = (smoothedMIDINote - Double(nearestNote)) * 100
        let absoluteDeviation = abs(deviation)
        let exitMargin = max(2.0, configuration.tolerance * 0.2)
        let tuned = isTuned
            ? absoluteDeviation <= configuration.tolerance + exitMargin
            : absoluteDeviation <= configuration.tolerance
        frequency = configuration.referencePitch * pow(2, (smoothedMIDINote - 69) / 12)
        cents = deviation
        midiNote = nearestNote
        if !hasHeardNote { hasHeardNote = true }
        status = tuned ? "In tune" : (deviation > 0 ? "Sharp" : "Flat")
        isTuned = tuned

        updateHaptics(cents: deviation)
    }

    private func updateHaptics(cents: Double) {
        if configuration.hapticsEnabled,
           abs(cents) > configuration.tolerance,
           abs(cents) <= configuration.tolerance + 15 {
            lockHaptic.prepare()
        }

        guard isTuned else {
            hapticTask?.cancel()
            hapticSent = false
            return
        }

        guard configuration.hapticsEnabled, !hapticSent else { return }
        hapticSent = true
        lockHaptic.prepare()
        hapticTask?.cancel()
        hapticTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(90))
            guard let self,
                  !Task.isCancelled,
                  self.isTuned else { return }
            self.lockHaptic.impactOccurred(intensity: 0.82)
        }
    }

    private func startFadeTimer() {
        fadeTimer?.invalidate()
        fadeTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.tracker.expire(at: ProcessInfo.processInfo.systemUptime) {
                    self.clearReading()
                }
            }
        }
    }

    /// Clears the reading and publishes a fresh status. Only the audio path calls
    /// this, so a settings change never costs the user the reading they are on.
    private func clearReading(status newStatus: String? = nil, denied: Bool = false) {
        frequency = nil
        cents = nil
        midiNote = nil
        isTuned = false
        microphoneDenied = denied
        status = newStatus ?? (denied ? "Microphone is off" : "Play a note")
        tracker.reset()
        hapticTask?.cancel()
        hapticSent = false
    }

    private func handleInterruption(_ notification: Notification) {
        guard let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
        if type == .began {
            isListening = false
            status = "Listening paused"
        } else {
            restartForRouteChange()
        }
    }

    private func restartForRouteChange() {
        guard shouldBeRunning, !microphoneDenied, !isStarting else { return }
        removeInputTapIfNeeded()
        audioEngine?.stop()
        configureAndStartAudio()
    }

    private func handleRouteChange(_ notification: Notification) {
        guard let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason),
              reason == .newDeviceAvailable || reason == .oldDeviceUnavailable else { return }
        restartForRouteChange()
    }
}
