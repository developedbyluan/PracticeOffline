import AVFoundation
import MediaPlayer
import SwiftUI
import UIKit

/// Port of src/components/player/AudioPlayerScreen.tsx: plays a downloaded file.
/// Keeps playing in the background, with lock-screen controls, until the player closes.
struct AudioPlayerScreen: View {
    let mediaId: Int
    /// The signed-in Clerk user, stored on the listening session.
    let userId: String?
    /// The downloaded file.
    let localURL: URL
    let title: String
    let author: String
    /// The saved thumbnail, or the online one; shown on the lock screen too.
    let artworkFile: URL?
    let artworkURL: String?
    let transcript: TranscriptResult?

    @State private var engine: PlaybackEngine?

    var body: some View {
        PlayerLayout(
            title: title,
            mediaId: mediaId,
            media: { ThumbnailImage(url: artworkURL, localFile: artworkFile) },
            transcript: transcript,
            currentTime: engine?.currentTime ?? 0,
            duration: engine?.duration ?? 0,
            isLoaded: engine?.isLoaded ?? false,
            playing: engine?.playing ?? false,
            onPlay: { engine?.play() },
            onPause: { engine?.pause() },
            onSeek: { seconds in await engine?.seek(to: seconds) }
        )
        .task(id: localURL) {
            let engine = PlaybackEngine(
                url: localURL, mediaId: mediaId, userId: userId,
                nowPlaying: .init(title: title, author: author, artworkFile: artworkFile,
                                  artworkURL: artworkURL, isVideo: false)
            )
            self.engine = engine
            await engine.load()
        }
        .onDisappear {
            // Saves the position, stops the sound and removes the lock-screen controls.
            engine?.stop()
        }
    }
}

/// Wraps AVPlayer and publishes what the screen shows: time, length, loaded, playing.
/// Used for audio and video lessons alike; the video screen also shows `avPlayer`'s picture.
/// Also does what has to keep working while the app is in the background or the screen
/// is locked: saving the position (port of usePlaybackPosition), counting listening time
/// (port of usePlayTimeTracking) and the lock-screen controls.
@MainActor @Observable
final class PlaybackEngine {
    struct NowPlaying {
        let title: String
        let author: String
        let artworkFile: URL?
        let artworkURL: String?
        let isVideo: Bool
    }

    private(set) var currentTime: Double = 0
    private(set) var duration: Double = 0
    private(set) var isLoaded = false
    private(set) var playing = false
    /// The file couldn't be opened or played.
    private(set) var failed = false
    /// A video that's taller than wide, which stays portrait in fullscreen.
    private(set) var videoIsPortrait = false

    /// The underlying player, so the video screen can show its picture.
    var avPlayer: AVPlayer { player }

    /// Save at least this often while playing.
    private static let saveEverySeconds: Double = 5
    /// The lock screen's skip buttons, the same as the player's.
    private static let skipSeconds: Double = 5
    /// Pressing Play this close to the end starts the lesson again from the beginning.
    private static let endToleranceSeconds: Double = 0.25

    @ObservationIgnored private let player: AVPlayer
    @ObservationIgnored private let mediaId: Int
    @ObservationIgnored private let nowPlaying: NowPlaying
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var lastSaved: Double = 0
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private var commandTargets: [(MPRemoteCommand, Any)] = []
    @ObservationIgnored private var appObservers: [any NSObjectProtocol] = []
    @ObservationIgnored private var artwork: MPMediaItemArtwork?
    /// Goes up on every Pause, so a restart from the end knows if Pause came in meanwhile.
    @ObservationIgnored private var pauseCount = 0
    /// This visit's listening session.
    @ObservationIgnored private let playTime: PlayTimeTracker

    /// `userId`: the signed-in Clerk user, stored on the listening session.
    init(url: URL, mediaId: Int, userId: String?, nowPlaying: NowPlaying) {
        player = AVPlayer(url: url)
        self.mediaId = mediaId
        self.nowPlaying = nowPlaying
        // The session starts when the player opens.
        playTime = PlayTimeTracker(mediaId: mediaId, userId: userId)
    }

    /// Reads the file's length, jumps to where the lesson was left off (paused), then
    /// starts reporting the time 10 times a second (the Android app uses 4; more often
    /// keeps the repeat range's loop tight).
    func load() async {
        // Play even when the iPhone's silent switch is on, and keep playing in the
        // background or with the screen locked. Other apps' audio pauses.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try? AVAudioSession.sharedInstance().setActive(true)

        guard let asset = player.currentItem?.asset else { failed = true; return }
        let loaded = try? await asset.load(.duration, .isPlayable)
        guard !Task.isCancelled, !stopped else { return } // closed while loading
        // e.g. a damaged file, or a format iPhones can't play (such as .webm).
        guard let (length, isPlayable) = loaded, isPlayable else {
            failed = true
            return
        }
        duration = length.seconds.isFinite ? length.seconds : 0
        if nowPlaying.isVideo { videoIsPortrait = await Self.isPortrait(asset) }

        // Open where the lesson was left off. Done before the time is reported, so the
        // 0 the player starts at never overwrites the saved position.
        let resume = PlaybackPositions.resumePosition(mediaId: mediaId)
        lastSaved = resume
        if resume > 0, resume < duration {
            await seek(to: resume)
        }
        guard !stopped else { return }

        // Also called when playback starts or stops, and after a seek.
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated { self?.update(time) }
        }
        watchAppState()
        watchEnd()
        watchSystemPauses()
        isLoaded = true
        setUpLockScreen()
        await loadArtwork()
    }

    private func update(_ time: CMTime) {
        currentTime = time.seconds.isFinite ? time.seconds : 0
        let wasPlaying = playing
        // A rate of 0 also counts as stopped: at the end of the file the last time update
        // can arrive before the status says "paused".
        playing = player.timeControlStatus != .paused && player.rate != 0
        if wasPlaying != playing {
            updateNowPlaying()
            // On pause, including reaching the end, a phone call, or the lock screen.
            if !playing { savePosition() }
        }
        // Every few seconds of playback.
        if playing, abs(currentTime - lastSaved) >= Self.saveEverySeconds { savePosition() }
        // Listening time counts only while sound is actually coming out: not while paused,
        // loading or seeking.
        playTime.setPlaying(player.timeControlStatus == .playing)
        playTime.tick()
    }

    func play() {
        // Nothing to play if the file didn't load (e.g. a damaged file).
        guard isLoaded, !failed, !stopped else { return }
        // At the end there's nothing left to play: start again from the beginning
        // (the player's button does this itself; this covers the lock screen's Play).
        if duration > 0, currentTime >= duration - Self.endToleranceSeconds {
            let request = pauseCount
            playing = true
            Task {
                await seek(to: 0)
                // Unless Pause was pressed (or the player closed) during the jump back.
                guard !stopped, pauseCount == request else { return }
                player.play()
                playing = true
                updateNowPlaying()
            }
            return
        }
        player.play()
        playing = true
        updateNowPlaying()
    }

    /// The file played to the end: AVPlayer stops by itself, and the time updates stop
    /// with it, so the screen and lock screen are told here.
    private func reachedEnd() {
        guard !stopped else { return }
        currentTime = duration
        playing = false
        playTime.setPlaying(false)
        // Saved as finished, so the next open starts from the beginning.
        savePosition()
        updateNowPlaying()
    }

    func pause() {
        pauseCount += 1
        // Before pausing, so the speed change isn't taken for a pause by iOS.
        playing = false
        player.pause()
        playTime.setPlaying(false)
        updateNowPlaying()
        savePosition()
    }

    func seek(to seconds: Double) async {
        let target = CMTime(seconds: max(0, min(seconds, duration)), preferredTimescale: 600)
        // A seek stops the listening clock; it restarts once sound plays again.
        playTime.setPlaying(false)
        await player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        playTime.setPlaying(!stopped && player.timeControlStatus == .playing)
        currentTime = target.seconds
        updateNowPlaying()
    }

    /// Saves the position, stops playback and clears the lock screen when the player closes.
    func stop() {
        guard !stopped else { return }
        savePosition()
        // Ends the listening session (dropped if under a second of playing).
        playTime.finish()
        stopped = true
        player.pause()
        playing = false
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        appObservers.forEach(NotificationCenter.default.removeObserver)
        appObservers = []
        for (command, target) in commandTargets { command.removeTarget(target) }
        commandTargets = []
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Whether the video's picture, as shown (after any rotation), is taller than wide.
    private nonisolated static func isPortrait(_ asset: AVAsset) async -> Bool {
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let (size, transform) = try? await track.load(.naturalSize, .preferredTransform)
        else { return false }
        let shown = CGRect(origin: .zero, size: size).applying(transform)
        return abs(shown.height) > abs(shown.width)
    }

    // MARK: - Position

    private func savePosition() {
        guard isLoaded, !stopped, duration > 0 else { return }
        PlaybackPositions.save(mediaId: mediaId, seconds: currentTime, duration: duration)
        lastSaved = currentTime
    }

    /// Tells `reachedEnd()` when the file has played to the end. Removed in `stop()`.
    private func watchEnd() {
        let observer = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: player.currentItem, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reachedEnd() }
        }
        appObservers.append(observer)
    }

    /// iOS can pause the player without telling the screen: a phone call or headphones taken
    /// out. The button then still showed Pause.
    /// The time updates stop when the player stops, so watch the player's speed instead.
    private func watchSystemPauses() {
        let rate = NotificationCenter.default.addObserver(
            forName: AVPlayer.rateDidChangeNotification, object: player, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.rateChanged() }
        }
        appObservers.append(rate)
    }

    private func rateChanged() {
        guard !stopped, player.rate == 0, playing else { return }
        // Paused by iOS, not by Pause (which sets `playing` to false first).
        playing = false
        playTime.setPlaying(false)
        updateNowPlaying()
        savePosition()
    }

    /// When the app leaves the screen. Playback goes on; this is in case the app is then closed.
    private func watchAppState() {
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            let observer = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.savePosition()
                    self?.playTime.checkpoint()
                }
            }
            appObservers.append(observer)
        }
    }

    // MARK: - Lock screen

    /// Play, pause, 5 s back and forward, and dragging the progress bar, on the lock screen
    /// and in Control Centre.
    private func setUpLockScreen() {
        let center = MPRemoteCommandCenter.shared()
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: Self.skipSeconds)]
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: Self.skipSeconds)]

        addTarget(center.playCommand) { $0.play() }
        addTarget(center.pauseCommand) { $0.pause() }
        addTarget(center.togglePlayPauseCommand) { $0.playing ? $0.pause() : $0.play() }
        addTarget(center.skipBackwardCommand) { engine in
            Task { await engine.seek(to: engine.currentTime - Self.skipSeconds) }
        }
        addTarget(center.skipForwardCommand) { engine in
            Task { await engine.seek(to: engine.currentTime + Self.skipSeconds) }
        }
        addTarget(center.changePlaybackPositionCommand) { engine, event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return }
            let position = event.positionTime
            Task { await engine.seek(to: position) }
        }
        updateNowPlaying()
    }

    private func addTarget(_ command: MPRemoteCommand, _ action: @escaping (PlaybackEngine) -> Void) {
        addTarget(command) { engine, _ in action(engine) }
    }

    private func addTarget(_ command: MPRemoteCommand,
                           _ action: @escaping @MainActor (PlaybackEngine, MPRemoteCommandEvent) -> Void) {
        command.isEnabled = true
        let target = command.addTarget(handler: Self.commandHandler(engine: self, action: action))
        commandTargets.append((command, target))
    }

    /// iOS may call lock-screen handlers off the main thread, so the handler itself must
    /// not belong to the main actor: it hops there to do the work.
    private nonisolated static func commandHandler(
        engine: PlaybackEngine,
        action: @escaping @MainActor (PlaybackEngine, MPRemoteCommandEvent) -> Void
    ) -> @Sendable (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        { [weak engine] event in
            nonisolated(unsafe) let event = event
            Task { @MainActor in
                guard let engine, !engine.stopped else { return }
                action(engine, event)
            }
            return .success
        }
    }

    /// Title, author, picture, length and where playback is. iOS moves the time along by
    /// itself from the rate, so this only needs updating on play, pause and seeks.
    private func updateNowPlaying() {
        guard isLoaded, !stopped else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: nowPlaying.title,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyMediaType: (nowPlaying.isVideo
                ? MPNowPlayingInfoMediaType.video : MPNowPlayingInfoMediaType.audio).rawValue,
        ]
        if !nowPlaying.author.isEmpty { info[MPMediaItemPropertyArtist] = nowPlaying.author }
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// The saved thumbnail, or the online one (kept on the phone after the first load).
    private func loadArtwork() async {
        var data: Data?
        if let file = nowPlaying.artworkFile { data = await ThumbnailStore.localData(at: file) }
        if data == nil, let url = nowPlaying.artworkURL, !url.isEmpty { data = await ThumbnailStore.data(for: url) }
        guard let data, let image = UIImage(data: data), !stopped else { return }
        artwork = Self.makeArtwork(image)
        updateNowPlaying()
    }

    /// iOS asks for the picture from a background thread, so this must not belong to the
    /// main actor (that's what crashed the first version).
    private nonisolated static func makeArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
    }
}
