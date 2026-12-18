import AVKit
import Photos
import SwiftUI

/// This lesson's shadowing recordings: watch, share, save to Photos, delete.
struct RecordingsSheet: View {
    let mediaId: Int
    let lessonTitle: String

    @Environment(\.dismiss) private var dismiss
    @State private var store = ShadowRecordings.shared
    @State private var watching: ShadowRecording?
    @State private var confirmDelete: ShadowRecording?

    var body: some View {
        let recordings = store.list(mediaId: mediaId)
        NavigationStack {
            Group {
                if recordings.isEmpty {
                    EmptyState("No recordings yet", systemImage: "video.circle",
                               message: "Tap Record in the player to film yourself shadowing this lesson.")
                } else {
                    List {
                        Section {
                            ForEach(recordings) { recording in
                                RecordingRow(recording: recording) { watching = recording }
                                    .swipeActions {
                                        Button("Delete", role: .destructive) { confirmDelete = recording }
                                    }
                            }
                        } footer: {
                            Text("Recordings stay on this phone. Swipe left to delete one.")
                        }
                    }
                }
            }
            .navigationTitle("My recordings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .alert("Delete this recording?", isPresented: Binding(
                get: { confirmDelete != nil },
                set: { if !$0 { confirmDelete = nil } }
            )) {
                Button("Delete", role: .destructive) {
                    if let confirmDelete { store.delete(confirmDelete) }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("It will be removed from this phone. Copies saved to Photos stay there.")
            }
            .sheet(item: $watching) { recording in
                RecordingPlayer(recording: recording)
            }
        }
        .toastHost()
    }
}

/// Date, length and size, with Share and Save to Photos.
private struct RecordingRow: View {
    let recording: ShadowRecording
    let onWatch: () -> Void

    @State private var duration: Double?
    @State private var saving = false

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onWatch) {
                HStack(spacing: 12) {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(.blue)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(recording.date.formatted(date: .abbreviated, time: .shortened))
                            .foregroundStyle(.primary)
                        Text(details)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Plays this recording")

            Button {
                Task { await saveToPhotos() }
            } label: {
                Image(systemName: saving ? "hourglass" : "square.and.arrow.down")
                    .font(.system(size: 20))
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(.borderless)
            .disabled(saving)
            .accessibilityLabel("Save to Photos")

            ShareLink(item: recording.url) {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 20))
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Share")
        }
        .task { duration = await ShadowRecordings.duration(of: recording.url) }
    }

    private var details: String {
        let size = ByteCountFormatter.string(fromByteCount: recording.size, countStyle: .file)
        guard let duration else { return size }
        return "\(formatTime(duration)) · \(size)"
    }

    private func saveToPhotos() async {
        saving = true
        defer { saving = false }
        guard await PhotosSaver.requestAccess() else {
            Toast.show("Allow adding to Photos in Settings to save recordings.")
            return
        }
        do {
            try await PhotosSaver.saveVideo(recording.url)
            Toast.show("Saved to Photos")
        } catch {
            print("Couldn't save to Photos:", error)
            Toast.show("Couldn't save to Photos. Please try again.")
        }
    }
}

/// Off the main thread: Photos calls back on its own queue.
private enum PhotosSaver {
    @concurrent
    nonisolated static func requestAccess() async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        return status == .authorized || status == .limited
    }

    @concurrent
    nonisolated static func saveVideo(_ url: URL) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
        }
    }
}

/// Plays one recording.
private struct RecordingPlayer: View {
    let recording: ShadowRecording
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?

    var body: some View {
        NavigationStack {
            Group {
                if let player {
                    VideoPlayer(player: player)
                } else {
                    Color.black
                }
            }
            .ignoresSafeArea(edges: .bottom)
            .navigationTitle(recording.date.formatted(date: .abbreviated, time: .shortened))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear {
            let player = AVPlayer(url: recording.url)
            self.player = player
            player.play()
        }
        .onDisappear { player?.pause() }
    }
}
