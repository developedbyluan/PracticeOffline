import Observation

/// Which tab is showing, shared so other screens can switch tabs (e.g. signing out
/// returns to Home for the next sign-in).
@MainActor @Observable
final class AppNavigation {
    static let shared = AppNavigation()

    enum Tab: Hashable { case home, sessions, settings }

    var tab: Tab = .home

    private init() {}
}
