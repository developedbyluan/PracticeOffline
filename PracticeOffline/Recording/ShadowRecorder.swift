import AVFoundation
import Observation

/// Records the learner's face and voice with the front camera while a lesson plays, for
/// shadowing practice. Recordings stay on the phone (see ShadowRecordings).
///
/// The camera session lives in `CaptureEngine`, which works on its own queue; the
/// "file finished" callback arrives off the main thread and is passed back to the main
/// thread before anything else happens (framework callbacks on the main actor crash).
@MainActor @Observable
final class ShadowRecorder {
    enum State: Equatable {
        case idle
        case starting
        case recording(since: Date)
        case stopping
    }

    private(set) var state: State = .idle
    /// For the preview: nil until the camera has been set up once.
    private(set) var session: AVCaptureSession?

    var isRecording: Bool { if case .recording = state { true } else { false } }
    var isBusy: Bool { state == .starting || state == .stopping }

    /// Longest recording, so a forgotten one can't fill the phone.
    private static let maxDuration: Double = 30 * 60

    private var engine: CaptureEngine?
    /// True from the moment writing is asked for until the file is closed: then
    /// `finished` is sure to come.
    private var writing = false

    /// Asks for camera and microphone access if needed, sets up the camera and starts
    /// recording. Shows a message and returns false if it can't.
    func start(mediaId: Int) async -> Bool {
        guard state == .idle else { return false }
        state = .starting

        guard await Self.requestAccess(.video) else {
            Toast.show("Allow the camera in Settings to record yourself.")
            state = .idle
            return false
        }
        guard await Self.requestAccess(.audio) else {
            Toast.show("Allow the microphone in Settings to record yourself.")
            state = .idle
            return false
        }
        guard state == .starting else { return false }   // stopped while asking

        if engine == nil {
            guard let made = await CaptureEngine.make(maxDuration: Self.maxDuration) else {
                Toast.show("Camera isn't available on this device.")
                state = .idle
                return false
            }
            engine = made
            session = made.session
        }
        guard let engine else { return false }

        if !Self.wearingHeadphones() {
            Toast.show("Wear headphones so only your voice is recorded.")
        }
        // Record and play at the same time. The lesson keeps playing.
        do {
            try AVAudioSession.sharedInstance().setCategory(
                .playAndRecord, mode: .default, options: [.allowBluetoothA2DP, .defaultToSpeaker])
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            print("Recorder: couldn't set up the microphone:", error)
        }

        let url: URL
        do {
            url = try ShadowRecordings.shared.newFileURL(mediaId: mediaId)
        } catch {
            print("Recorder: couldn't make the folder:", error)
            Toast.show("Couldn't start recording. Please try again.")
            restorePlaybackAudio()
            state = .idle
            return false
        }
        writing = true
        await engine.startRecording(to: url) { [weak self] result in
            // Called on the main thread when the file is closed.
            self?.finished(result)
        }
        guard state == .starting else { return true }    // stopped while starting
        state = .recording(since: .now)
        print("Recorder: recording to", url.lastPathComponent)
        return true
    }

    /// Ends the recording; it's saved when the file closes.
    func stop() {
        switch state {
        case .recording, .starting:
            state = .stopping
            if writing {
                engine?.stopRecording()
            } else {
                // Nothing is being written, so finished() won't come.
                finishedWithoutFile()
            }
        case .idle, .stopping:
            break
        }
    }

    /// Turns the camera off completely (when the player closes).
    func shutDown() {
        stop()
        engine?.stopSession()
    }

    private func finished(_ result: CaptureEngine.Result) {
        writing = false
        switch result {
        case .saved(let url):
            print("Recorder: saved", url.lastPathComponent, "on main thread =", Thread.isMainThread)
            ShadowRecordings.shared.added()
            Toast.show("Recording saved")
        case .failed(let url, let error):
            print("Recorder: recording failed:", error)
            try? FileManager.default.removeItem(at: url)
            Toast.show("Couldn't save the recording.")
        }
        restorePlaybackAudio()
        state = .idle
    }

    private func finishedWithoutFile() {
        restorePlaybackAudio()
        state = .idle
    }

    /// Back to what the player uses (PlaybackEngine.load): playback only, spoken audio.
    private func restorePlaybackAudio() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
    }

    private static func wearingHeadphones() -> Bool {
        let headphones: Set<AVAudioSession.Port> = [.headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .usbAudio]
        return AVAudioSession.sharedInstance().currentRoute.outputs.contains { headphones.contains($0.portType) }
    }

    @concurrent
    private nonisolated static func requestAccess(_ type: AVMediaType) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: type) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: type)
        default: return false
        }
    }
}

/// The camera and microphone session. Everything touching it runs on `queue`.
nonisolated final class CaptureEngine: NSObject, AVCaptureFileOutputRecordingDelegate, @unchecked Sendable {
    enum Result {
        case saved(URL)
        case failed(URL, any Error)
    }

    let session = AVCaptureSession()
    private let output = AVCaptureMovieFileOutput()
    private let queue = DispatchQueue(label: "ShadowRecorder.capture")
    /// Set on `queue` when recording starts; called on the main thread when it ends.
    private var onFinish: (@MainActor (Result) -> Void)?
    /// Stop was asked for before the file had really started (only touched on `queue`).
    private var stopWhenStarted = false

    private override init() { super.init() }

    /// Front camera + microphone, 720p. nil when there's no front camera (the Simulator).
    static func make(maxDuration: Double) async -> CaptureEngine? {
        let engine = CaptureEngine()
        let ok: Bool = await withCheckedContinuation { continuation in
            engine.queue.async { continuation.resume(returning: engine.configure(maxDuration: maxDuration)) }
        }
        return ok ? engine : nil
    }

    private func configure(maxDuration: Double) -> Bool {
        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front),
              let cameraInput = try? AVCaptureDeviceInput(device: camera),
              let mic = AVCaptureDevice.default(for: .audio),
              let micInput = try? AVCaptureDeviceInput(device: mic)
        else { return false }

        session.beginConfiguration()
        // The app sets the audio session itself, so the lesson keeps playing.
        session.automaticallyConfiguresApplicationAudioSession = false
        if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
        guard session.canAddInput(cameraInput), session.canAddInput(micInput), session.canAddOutput(output) else {
            session.commitConfiguration()
            return false
        }
        session.addInput(cameraInput)
        session.addInput(micInput)
        session.addOutput(output)
        output.maxRecordedDuration = CMTime(seconds: maxDuration, preferredTimescale: 600)
        if let connection = output.connection(with: .video) {
            // Upright in portrait, and mirrored like the preview, so it looks like a mirror.
            if connection.isVideoRotationAngleSupported(90) { connection.videoRotationAngle = 90 }
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = true
            }
        }
        session.commitConfiguration()
        return true
    }

    /// Starts the camera if needed, then starts writing to `url`.
    func startRecording(to url: URL, onFinish: @escaping @MainActor (Result) -> Void) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                if !session.isRunning { session.startRunning() }
                self.onFinish = onFinish
                stopWhenStarted = false
                output.startRecording(to: url, recordingDelegate: self)
                continuation.resume()
            }
        }
    }

    func stopRecording() {
        queue.async { [self] in
            if output.isRecording {
                output.stopRecording()
            } else {
                // Writing hasn't begun yet: stop as soon as it does.
                stopWhenStarted = true
            }
        }
    }

    func stopSession() {
        queue.async { [self] in
            if session.isRunning { session.stopRunning() }
        }
    }

    // Called by AVFoundation on its own queue.
    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL,
                    from connections: [AVCaptureConnection]) {
        queue.async { [self] in
            if stopWhenStarted {
                stopWhenStarted = false
                self.output.stopRecording()
            }
        }
    }

    // Called by AVFoundation on its own queue.
    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection], error: (any Error)?) {
        // An interruption (e.g. the phone locked) still leaves a good file.
        let usable = error == nil
            || ((error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool ?? false)
        let result: Result = usable ? .saved(outputFileURL) : .failed(outputFileURL, error!)
        queue.async { [self] in
            let done = onFinish
            onFinish = nil
            stopWhenStarted = false
            DispatchQueue.main.async {
                MainActor.assumeIsolated { done?(result) }
            }
        }
    }
}
