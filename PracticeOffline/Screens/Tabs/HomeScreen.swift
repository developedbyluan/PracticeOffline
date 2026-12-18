import ClerkKit
import SwiftUI

/// Port of src/app/(tabs)/index.tsx: the user's favorite lessons.
/// Shows the saved list right away, then loads a fresh one. Pull down to refresh.
/// If loading fails, the list on screen stays with a banner explaining why.
/// Beyond the Android app: a search field filters the lessons by name, on the phone
/// (so it works offline too).
struct HomeScreen: View {
    /// `items` may be the saved copy. `problem` says why the latest request failed; with
    /// no saved copy (`items == nil`) the screen explains the problem with a Try again button.
    private struct FavoritesResult {
        let userId: String
        var items: [MediaItem]?
        var problem: LoadProblem?
    }

    /// Coming back to the app (or to this tab) refreshes the list at most this often.
    private static let refreshInterval: TimeInterval = 30

    @Environment(Clerk.self) private var clerk
    @Environment(\.scenePhase) private var scenePhase
    @State private var result: FavoritesResult?
    @State private var isRetrying = false
    @State private var lastFetchAt = Date.distantPast
    @State private var downloads = MediaDownloads.shared
    /// The lesson open in the player sheet.
    @State private var player: PlayerRequest?
    /// The search field's text.
    @State private var query = ""

    private var userId: String? { clerk.user?.id }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Home")
        }
        .task(id: userId) { await firstLoad() }
        // The player slides up over the tabs, like the Expo app's modal.
        .sheet(item: $player) { request in
            PlayerScreen(request: request)
        }
        .onChange(of: scenePhase) { _, phase in
            // Refresh when the app comes back to the foreground, so server updates are noticed.
            if phase == .active, let userId, isStale {
                Task { await fetchFresh(userId: userId) }
            }
        }
    }

    @ViewBuilder private var content: some View {
        if !clerk.isLoaded {
            ProgressView()
        } else if let userId {
            // A result for another user (or none yet) means this user's list is still loading.
            if let result, result.userId == userId {
                if let items = result.items {
                    list(items: items, problem: result.problem, userId: userId)
                } else {
                    loadFailed(problem: result.problem ?? .failed, userId: userId)
                }
            } else {
                ProgressView()
            }
        } else {
            Text("Sign in to see your favorites.")
        }
    }

    private func list(items: [MediaItem], problem: LoadProblem?, userId: String) -> some View {
        // Every lesson on the phone; the ones not in the list get their own section.
        let favoriteIds = Set(items.map(\.mediaId))
        let allLeftovers = downloads.downloadedItems().filter { !favoriteIds.contains($0.mediaId) }
        let nothingAtAll = items.isEmpty && allLeftovers.isEmpty
        // The search: lesson names containing the typed words, ignoring capitals and accents.
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let searching = !search.isEmpty
        let matches = { (name: String) in !searching || name.localizedStandardContains(search) }
        let shownItems = items.filter { matches($0.fileName) }
        let leftovers = allLeftovers.filter { matches($0.record.fileName ?? "Lesson \($0.mediaId)") }
        let noResults = searching && !nothingAtAll && shownItems.isEmpty && leftovers.isEmpty

        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 32) {
                if let problem {
                    StatusBanner(kind: problem)
                }
                if noResults {
                    EmptyState(
                        "No results",
                        systemImage: "magnifyingglass",
                        message: "No lesson names match \u{201C}\(search)\u{201D}."
                    )
                    .padding(.top, 40)
                } else if nothingAtAll {
                    noFavorites
                        // Fills the screen, so the message sits in the middle.
                        .containerRelativeFrame(.vertical) { height, _ in max(height - 40, 0) }
                } else if items.isEmpty && !searching {
                    Text("You have no favorites yet.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 16)
                }
                ForEach(shownItems) { item in
                    MediaCard(item: item) { player = $0 }
                }
                if !leftovers.isEmpty {
                    // No line above it when it's the only thing shown (a search).
                    notInFavorites(leftovers, divider: !shownItems.isEmpty || !searching)
                }
            }
            .padding(20)
        }
        .refreshable { await fetchFresh(userId: userId) }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search lessons")
    }

    /// No favorites and nothing downloaded.
    private var noFavorites: some View {
        EmptyState(
            "No favorites yet",
            systemImage: "heart",
            message: "Lessons you add to your favorites will show up here, ready to play even without internet. Pull down to check again."
        )
    }

    /// Downloads whose lesson left the favorites list. They stay on the phone until the
    /// user removes them, and still play offline.
    @ViewBuilder private func notInFavorites(_ leftovers: [DownloadedItem], divider: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if divider {
                Divider().padding(.bottom, 20)
            }
            Text("Not in favorites anymore")
                .font(.title3.bold())
                .accessibilityAddTraits(.isHeader)
            Text("Still on this phone. Remove them when you're done.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(.top, 8)
        ForEach(leftovers) { leftover in
            MediaCard(leftover: leftover) { player = $0 }
        }
    }

    /// Shown when the list couldn't load and there's no saved copy to fall back on.
    private func loadFailed(problem: LoadProblem, userId: String) -> some View {
        let offline = problem == .offline
        return EmptyState(
            title: offline ? "You're offline" : "Couldn't load your favorites",
            systemImage: offline ? "wifi.slash" : "info.circle",
            message: offline ? "Connect to the internet to load your favorites." : "Please try again in a moment."
        ) {
            Button {
                Task {
                    isRetrying = true
                    await fetchFresh(userId: userId)
                    isRetrying = false
                }
            } label: {
                if isRetrying {
                    ProgressView().frame(minWidth: 100)
                } else {
                    Text("Try again").frame(minWidth: 100)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(isRetrying)
        }
    }

    private var isStale: Bool {
        Date.now.timeIntervalSince(lastFetchAt) > Self.refreshInterval
    }

    /// Runs when the screen appears or the signed-in user changes.
    private func firstLoad() async {
        guard let userId else { return }
        if result?.userId == userId {
            // Already showing this user's list (e.g. switching back to this tab).
            if isStale { await fetchFresh(userId: userId) }
            return
        }
        // Show the saved list right away, then replace it with fresh data.
        if let cached = await FavoritesCache.load(userId: userId), self.userId == userId {
            result = FavoritesResult(userId: userId, items: cached, problem: nil)
        }
        await fetchFresh(userId: userId)
    }

    /// Fetches the latest list, saves it for offline use, and updates outdated downloads. If the request fails, the
    /// list on screen (saved or fresh) stays, with a banner saying why.
    private func fetchFresh(userId: String) async {
        lastFetchAt = .now
        do {
            let items = try await fetchFavorites(userId: userId)
            guard self.userId == userId else { return }
            Task { await FavoritesCache.save(items, userId: userId) }
            result = FavoritesResult(userId: userId, items: items, problem: nil)
            // Update downloaded lessons that changed on the server.
            downloads.syncDownloads(items)
        } catch {
            // Leaving the screen mid-request cancels it; that's not a failure.
            if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
            guard self.userId == userId else { return }
            print("Couldn't load favorites:", error)
            let problem: LoadProblem = isOfflineError(error) ? .offline : .failed
            let previous = result?.userId == userId ? result?.items : nil
            result = FavoritesResult(userId: userId, items: previous, problem: problem)
        }
    }
}
