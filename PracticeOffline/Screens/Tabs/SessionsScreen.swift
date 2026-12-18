import ClerkKit
import SwiftUI

/// Port of src/app/(tabs)/sessions.tsx: listening history, one row per lesson, most
/// listening time first. Only the signed-in user's sessions. Tapping a row opens that
/// lesson's sessions. The Upload button sends them to the server. Beyond the Android app:
/// a downloaded lesson's row has a Play button that opens the player.
struct SessionsScreen: View {
    @Environment(Clerk.self) private var clerk

    var body: some View {
        if clerk.isLoaded {
            SessionsList(userId: clerk.user?.id)
        } else {
            ProgressView()
        }
    }
}

/// The Sessions tab's content for one user (nil: nobody signed in).
struct SessionsList: View {
    let userId: String?

    private struct LessonRow: Identifiable {
        let mediaId: Int
        let name: String
        let thumbnailURL: String?
        let thumbnailFile: URL?
        let totalSeconds: Int
        let sessionCount: Int
        /// Opens the player; nil when the lesson isn't downloaded on this phone.
        let player: PlayerRequest?
        var id: Int { mediaId }
    }

    @State private var rows: [LessonRow]?
    @State private var uploading = false
    /// The lesson open in the player sheet.
    @State private var player: PlayerRequest?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Sessions")
                .toolbar {
                    // Only when there's something to upload.
                    if let rows, !rows.isEmpty {
                        ToolbarItem(placement: .topBarTrailing) { uploadButton }
                    }
                }
                .navigationDestination(for: LessonSessionsScreen.Route.self) { route in
                    LessonSessionsScreen(route: route)
                }
        }
        // The same player as the Home tab. Closing it reloads, so the new time shows.
        .sheet(item: $player, onDismiss: { Task { await load() } }) { request in
            PlayerScreen(request: request)
        }
        // Reload every time the tab is shown, so new sessions and deletions appear.
        .onAppear { Task { await load() } }
        .onChange(of: userId) { Task { await load() } }
    }

    @ViewBuilder private var content: some View {
        if userId == nil {
            Text("Sign in to see your listening history.")
                .foregroundStyle(.secondary)
        } else if let rows {
            if rows.isEmpty {
                EmptyState(
                    "No listening yet",
                    systemImage: "clock.arrow.circlepath",
                    message: "Play a lesson and your listening time will show up here."
                )
            } else {
                list(rows)
            }
        } else {
            ProgressView()
        }
    }

    private func list(_ rows: [LessonRow]) -> some View {
        let grandTotal = rows.reduce(0) { $0 + $1.totalSeconds }
        return List {
            Section {
                ForEach(rows) { row in
                    NavigationLink(value: LessonSessionsScreen.Route(mediaId: row.mediaId, name: row.name, userId: userId)) {
                        rowView(row)
                    }
                    .accessibilityActions {
                        if let request = row.player {
                            Button("Play") { player = request }
                        }
                    }
                }
            } header: {
                Text("Total \(formatDuration(grandTotal))")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .textCase(nil)
            }
        }
        .listStyle(.plain)
    }

    private func rowView(_ row: LessonRow) -> some View {
        let sessions = "\(row.sessionCount) \(row.sessionCount == 1 ? "session" : "sessions")"
        // At the largest text sizes the picture goes above the name, so the name has room.
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            Group {
                if row.thumbnailURL != nil || row.thumbnailFile != nil {
                    ThumbnailImage(url: row.thumbnailURL, localFile: row.thumbnailFile)
                        .scaledToFill()
                } else {
                    Color(.systemGray5)
                }
            }
            .frame(width: 96, height: 54)
            .clipShape(.rect(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 4) {
                Text(row.name)
                    .font(.headline)
                    .lineLimit(typeSize.isAccessibilitySize ? 4 : 2)
                Text("\(Text(formatDuration(row.totalSeconds)).fontWeight(.semibold).foregroundStyle(.primary)) · \(sessions)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let request = row.player {
                playButton(request)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(row.name), \(formatDuration(row.totalSeconds)), \(sessions)")
        .accessibilityHint("Shows each session")
    }

    /// A round blue Play button. Tapping it opens the player, not the row's sessions.
    private func playButton(_ request: PlayerRequest) -> some View {
        Button {
            player = request
        } label: {
            Image(systemName: "play.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(.blue, in: .circle)
                // A bigger tap area than the circle.
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        // Borderless, so only the button reacts, not the whole row.
        .buttonStyle(.borderless)
    }

    /// A blue pill; a spinner and "Uploading…" while it runs, and it can't be tapped twice.
    private var uploadButton: some View {
        Button {
            Task { await upload() }
        } label: {
            HStack(spacing: 6) {
                if uploading {
                    ProgressView().tint(.white).controlSize(.small)
                } else {
                    Image(systemName: "icloud.and.arrow.up")
                }
                Text(uploading ? "Uploading…" : "Upload")
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .frame(height: 34)
            .background(.blue, in: .capsule)
        }
        .buttonStyle(.plain)
        .disabled(uploading)
        .accessibilityLabel("Upload sessions")
        .accessibilityHint("Sends your sessions to the server and removes them from this phone")
    }

    /// Sends the sessions to the server; uploaded ones are deleted from the phone.
    private func upload() async {
        guard let userId, !uploading else { return }
        uploading = true
        let summary = await uploadSessions(userId: userId)
        Toast.show(summary.message)
        uploading = false
        await load()
    }

    private func load() async {
        guard let userId else { return }
        let totals = PlayTimeStore.shared.lessonTotals(userId: userId)
        let favorites = await FavoritesCache.load(userId: userId) ?? []
        guard self.userId == userId else { return }
        let byMediaId = Dictionary(favorites.map { ($0.mediaId, $0) }, uniquingKeysWith: { first, _ in first })
        let downloads = MediaDownloads.shared
        rows = totals.map { total in
            let item = byMediaId[total.mediaId]
            // A lesson that left the favorites list may still be downloaded.
            let download = item == nil ? downloads.downloadDetails(mediaId: total.mediaId) : nil
            let name = item?.fileName ?? download?.fileName
            let thumbnail = item?.fileThumbnailUrl ?? download?.thumbnailUrl
            let title = (name?.isEmpty == false ? name : nil) ?? "Lesson \(total.mediaId)"
            return LessonRow(
                mediaId: total.mediaId,
                name: title,
                thumbnailURL: thumbnail?.isEmpty == false ? thumbnail : nil,
                thumbnailFile: downloads.localThumbnailURL(mediaId: total.mediaId),
                totalSeconds: total.totalSeconds,
                sessionCount: total.sessionCount,
                player: playerRequest(mediaId: total.mediaId, title: title, author: item?.fileAuthor)
            )
        }
    }

    /// What the player needs, from the details saved with the download; nil if the
    /// lesson's file isn't on the phone.
    private func playerRequest(mediaId: Int, title: String, author: String?) -> PlayerRequest? {
        let downloads = MediaDownloads.shared
        guard let record = downloads.downloadDetails(mediaId: mediaId),
              downloads.localMediaURL(mediaId: mediaId, fileUrl: record.fileUrl) != nil else { return nil }
        let source = DownloadSource(
            mediaId: mediaId, fileUrl: record.fileUrl, fileJsonId: record.fileJsonId,
            thumbnailUrl: record.thumbnailUrl, updatedAtOfMedia: record.updatedAtOfMedia,
            fileName: record.fileName, fileAuthor: record.fileAuthor, fileSlug: record.fileSlug
        )
        return PlayerRequest(source: source, title: title, author: author ?? record.fileAuthor ?? "")
    }
}

/// Listening time as "45s", "3m 20s" or "1h 5m 10s". Units below the largest one are
/// always shown ("3m 0s"), so lengths line up in lists. Port of src/utils/formatDuration.ts.
func formatDuration(_ totalSeconds: Int) -> String {
    let seconds = max(0, totalSeconds)
    let h = seconds / 3600, m = (seconds % 3600) / 60, s = seconds % 60
    if h > 0 { return "\(h)h \(m)m \(s)s" }
    if m > 0 { return "\(m)m \(s)s" }
    return "\(s)s"
}
