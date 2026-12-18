import AVFoundation
import SwiftUI

/// Port of src/components/player/PlayerLayout.tsx: title, picture, transcript, seek bar,
/// play/pause, ±5 s, the hide-picture arrow, the repeat range (see docs/play-range.md)
/// the "Aa" text size, and the shadowing recorder (a selfie video while the lesson plays).
/// The player screen's look, shared by every player engine: each engine passes in its
/// state and controls; this view doesn't know what's playing.
/// The Favorites menu button comes in a later milestone.
struct PlayerLayout<Media: View>: View {
    let title: String
    /// Recordings are kept per lesson.
    let mediaId: Int
    /// The artwork (audio) or the video, shown full width.
    @ViewBuilder let media: Media
    /// nil while loading.
    let transcript: TranscriptResult?
    /// seconds
    let currentTime: Double
    /// seconds; 0 until loaded
    let duration: Double
    let isLoaded: Bool
    let playing: Bool
    let onPlay: () -> Void
    let onPause: () -> Void
    let onSeek: (Double) async -> Void
    /// False while fullscreen video is open: a recording stops.
    var recordingAllowed = true

    /// How close to the end counts as finished, so Play starts again from the beginning.
    private static var endToleranceSeconds: Double { 0.25 }
    /// Pressing Play this close after a range's End (while paused) plays the range again.
    private static var rangeRestartAfterSeconds: Double { 0.5 }
    /// Jump back this close to End, to make up a little for the time updates' spacing.
    private static var loopEarlySeconds: Double { 0.05 }
    /// A bigger step between two time updates is a seek, not playback crossing End.
    private static var maxTickSeconds: Double { 1.5 }
    private static var playButtonSize: CGFloat { 76 }
    private static var skipSeconds: Double { 5 }

    /// The part of the lesson playing on repeat. Not saved: closing the player clears it.
    @State private var range: PlayRange?
    /// Set while the jump back to Start is landing, so it never seeks twice.
    @State private var jumping = false
    /// Hides the picture to give the transcript more room. Not saved.
    @State private var mediaHidden = false
    @AppStorage(TranscriptTextSize.storageKey) private var textSizeIndex = TranscriptTextSize.defaultIndex
    /// The selfie recorder. Not saved: closing the player stops it.
    @State private var recorder = ShadowRecorder()
    @State private var recordings = ShadowRecordings.shared
    @State private var showRecordings = false
    @Environment(\.scenePhase) private var scenePhase

    private var lines: [TranscriptLine]? {
        if case .lines(let lines) = transcript { lines } else { nil }
    }

    /// Waits for the transcript, so it starts from the right line, and for the length.
    private var canUseRange: Bool {
        isLoaded && duration > 0 && transcript != nil
    }

    var body: some View {
        VStack(spacing: 0) {
            Text(title)
                .font(.headline)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                // The transcript needs the room; it has its own "Aa" size.
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
                .accessibilityAddTraits(.isHeader)

            if !mediaHidden {
                media
                    .frame(maxWidth: .infinity)
                    .aspectRatio(16 / 9, contentMode: .fit)
            }

            // The arrow that hides or shows the picture, on the right above the transcript.
            HStack {
                Spacer()
                Button {
                    mediaHidden.toggle()
                } label: {
                    Image(systemName: mediaHidden ? "chevron.down" : "chevron.up")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.gray)
                        .frame(width: 44, height: 32)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(mediaHidden ? "Show picture" : "Hide picture")
            }
            .padding(.horizontal, 12)

            transcriptArea
                .padding(.horizontal, 24)

            SeekBar(currentTime: currentTime, duration: duration, onSeek: onSeek)
                .padding(.horizontal, 24)
                .padding(.top, 8)

            controls
                .padding(.top, 16)

            menu
                .padding(.top, 12)
        }
        .padding(.top, 24)
        .padding(.bottom, 16)
        .onChange(of: currentTime) { previous, current in
            loopIfNeeded(previous: previous, current: current)
        }
        // The selfie preview, top right, over the picture.
        .overlay(alignment: .topTrailing) {
            if recorder.isRecording || recorder.state == .starting, let session = recorder.session {
                SelfiePreview(session: session, since: recordingSince)
                    .padding(.top, 64)
                    .padding(.trailing, 12)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: recorder.isRecording)
        .sheet(isPresented: $showRecordings) {
            RecordingsSheet(mediaId: mediaId, lessonTitle: title)
        }
        // A recording ends when the player closes, fullscreen opens, or the app leaves.
        .onDisappear { recorder.shutDown() }
        .onChange(of: recordingAllowed) { _, allowed in
            if !allowed { recorder.stop() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { recorder.stop() }
        }
    }

    private var recordingSince: Date? {
        if case .recording(let since) = recorder.state { since } else { nil }
    }

    // MARK: - Parts

    @ViewBuilder private var transcriptArea: some View {
        switch transcript {
        case nil:
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .error(let message):
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        case .lines(let lines):
            TranscriptView(
                lines: lines,
                currentTime: currentTime,
                onSeek: onSeek,
                textSize: TranscriptTextSize.at(textSizeIndex),
                range: range,
                onLineLongPress: range == nil ? nil : { extendRange(toLine: $0) }
            )
        }
    }

    /// While a range is on, Start and End sit on either side of Play.
    private var controls: some View {
        HStack(spacing: 0) {
            Group {
                if let range {
                    RangeEnd(label: "Start", time: range.start, currentTime: currentTime, onSet: setStartHere)
                } else {
                    SkipButton(seconds: -Self.skipSeconds, enabled: isLoaded) { skip(-Self.skipSeconds) }
                }
            }
            .frame(maxWidth: .infinity)

            Button {
                Task { await togglePlay() }
            } label: {
                ZStack {
                    Circle().fill(Color(.systemGray4))
                    if isLoaded {
                        Image(systemName: playing ? "pause.fill" : "play.fill")
                            .font(.system(size: 32))
                            .foregroundStyle(.black)
                    } else {
                        ProgressView().tint(.black)
                    }
                }
                .frame(width: Self.playButtonSize, height: Self.playButtonSize)
            }
            .buttonStyle(.plain)
            .disabled(!isLoaded)
            .accessibilityLabel(playing ? "Pause" : "Play")

            Group {
                if let range {
                    RangeEnd(label: "End", time: range.end, currentTime: currentTime, onSet: setEndHere)
                } else {
                    SkipButton(seconds: Self.skipSeconds, enabled: isLoaded) { skip(Self.skipSeconds) }
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    /// Grey and smaller than the playback controls, so it reads as secondary.
    private var menu: some View {
        let textSize = TranscriptTextSize.at(textSizeIndex)
        let recordingCount = recordings.count(mediaId: mediaId)
        return HStack(spacing: 20) {
            MenuButton(systemImage: "textformat.size", caption: "Text size", color: .gray) {
                textSizeIndex = TranscriptTextSize.next(after: textSizeIndex)
            }
            .accessibilityLabel("Transcript text size: \(textSize.name)")
            .accessibilityHint("Changes to the next size")

            MenuButton(systemImage: "repeat", caption: "Range", color: range == nil ? .gray : .blue) {
                Task { await toggleRange() }
            }
            .disabled(!canUseRange && range == nil)
            .opacity(!canUseRange && range == nil ? 0.35 : 1)
            .accessibilityLabel(range == nil ? "Repeat a range" : "Stop repeating")
            .accessibilityHint(range == nil ? "Repeats the current line. Long-press lines to add them." : "")
            .accessibilityAddTraits(range == nil ? [] : .isSelected)

            MenuButton(systemImage: recorder.isRecording ? "stop.circle.fill" : "record.circle",
                       caption: recorder.isRecording ? "Stop" : "Record",
                       color: recorder.isRecording ? .red : .gray) {
                Task { await toggleRecording() }
            }
            .disabled(recorder.isBusy || !isLoaded || !recordingAllowed)
            .accessibilityLabel(recorder.isRecording ? "Stop recording" : "Record yourself")
            .accessibilityHint(recorder.isRecording ? "" : "Films you with the front camera while the lesson plays")

            MenuButton(systemImage: "video", caption: recordingCount > 0 ? "Recordings (\(recordingCount))" : "Recordings",
                       color: .gray) {
                showRecordings = true
            }
            .disabled(recorder.isRecording)
            .accessibilityLabel("My recordings, \(recordingCount)")
        }
    }

    // MARK: - Actions

    private func togglePlay() async {
        if playing {
            onPause()
            return
        }
        if let range,
           currentTime >= range.end - Self.endToleranceSeconds,
           currentTime <= range.end + Self.rangeRestartAfterSeconds {
            // Paused at the range's End: play the range again.
            await onSeek(range.start)
        } else if duration > 0, currentTime >= duration - Self.endToleranceSeconds {
            // Finished: start again from the beginning.
            await onSeek(0)
        }
        onPlay()
    }

    /// Starts recording and plays the lesson, or stops recording (the lesson keeps going).
    private func toggleRecording() async {
        if recorder.isRecording {
            recorder.stop()
            return
        }
        guard await recorder.start(mediaId: mediaId) else { return }
        if !playing { await togglePlay() }
    }

    private func skip(_ delta: Double) {
        Task { await onSeek(min(duration, max(0, currentTime + delta))) }
    }

    private func toggleRange() async {
        if range != nil {
            range = nil
            return
        }
        var next = PlayRange.initial(lines: lines, currentTime: currentTime, duration: duration)
        if next == nil {
            next = PlayRange.withoutLines(currentTime: currentTime, duration: duration)
            Toast.show("No subtitles here. Use ◎ to set Start and End.")
        }
        guard let next else { return }
        range = next
        await onSeek(next.start)
    }

    private func setStartHere() {
        guard let range else { return }
        let change = range.withStart(currentTime, duration: duration)
        self.range = change.range
        if let notice = change.notice { Toast.show(notice) }
    }

    private func setEndHere() {
        guard let range else { return }
        let change = range.withEnd(currentTime)
        self.range = change.range
        if let notice = change.notice { Toast.show(notice) }
        // Play the new range from the start right away.
        Task { await onSeek(change.range.start) }
    }

    private func extendRange(toLine index: Int) {
        guard let lines, let range, lines.indices.contains(index) else { return }
        self.range = range.extended(toLine: index, of: lines, duration: duration)
    }

    /// When playback runs across End from inside the range, jump back to Start. A seek past
    /// End doesn't loop, so the user can look for a new End.
    private func loopIfNeeded(previous: Double, current: Double) {
        guard let range else {
            jumping = false
            return
        }
        if jumping {
            if current < range.end { jumping = false }
            return
        }
        guard playing else { return }
        let crossedEnd = previous < range.end
            && current >= range.end - Self.loopEarlySeconds
            && current - previous < Self.maxTickSeconds
        if crossedEnd {
            jumping = true
            Task { await onSeek(range.start) }
        }
    }
}

/// One end of the repeat range: "Start: 00:12" and a ◎ button that moves it to the
/// current playback time.
private struct RangeEnd: View {
    let label: String
    let time: Double
    let currentTime: Double
    let onSet: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text("\(Text("\(label): ").foregroundStyle(.secondary))\(Text(formatTime(time)).fontWeight(.semibold))")
                .font(.callout.monospacedDigit())
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            Button(action: onSet) {
                Image(systemName: "smallcircle.filled.circle")
                    .font(.system(size: 24))
                    .foregroundStyle(.blue)
                    .frame(width: 36, height: 36)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Set \(label.lowercased()) to current time, now \(formatTime(currentTime))")
        }
    }
}

/// Back or forward 5 seconds.
private struct SkipButton: View {
    let seconds: Double
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: seconds < 0 ? "gobackward.5" : "goforward.5")
                .font(.system(size: 32))
                .foregroundStyle(.primary)
                .frame(width: 56, height: 56)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .accessibilityLabel(seconds < 0 ? "Back 5 seconds" : "Forward 5 seconds")
    }
}

/// The small mirrored camera picture with a red dot and the recording time.
private struct SelfiePreview: View {
    let session: AVCaptureSession
    let since: Date?

    var body: some View {
        CameraPreview(session: session)
            .frame(width: 112, height: 150)
            .clipShape(.rect(cornerRadius: 14))
            .overlay(alignment: .bottom) {
                if let since {
                    HStack(spacing: 4) {
                        Circle().fill(.red).frame(width: 8, height: 8)
                        TimelineView(.periodic(from: since, by: 1)) { context in
                            Text(formatTime(context.date.timeIntervalSince(since)))
                                .font(.caption2.monospacedDigit().weight(.semibold))
                                .foregroundStyle(.white)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.black.opacity(0.55), in: .capsule)
                    .padding(.bottom, 6)
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(.white.opacity(0.8), lineWidth: 2))
            .shadow(radius: 6)
            .accessibilityElement()
            .accessibilityLabel("Recording")
    }
}

/// A grey icon with a small caption under it.
private struct MenuButton: View {
    let systemImage: String
    let caption: String
    let color: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: systemImage)
                    .font(.system(size: 20))
                Text(caption)
                    .font(.caption)
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            }
            .foregroundStyle(color)
            .frame(minWidth: 64)
            .padding(.vertical, 4)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

/// A full-screen message instead of the player, e.g. when the lesson isn't downloaded.
struct PlayerMessage: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
