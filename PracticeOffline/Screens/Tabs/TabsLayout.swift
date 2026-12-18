import SwiftUI

/// Port of src/app/(tabs)/_layout.tsx: the bottom tabs. The Android app's Pinned tab is
/// left out on purpose.
struct TabsLayout: View {
    @State private var navigation = AppNavigation.shared

    var body: some View {
        TabView(selection: $navigation.tab) {
            HomeScreen()
                .tabItem { Label("Home", systemImage: "house") }
                .tag(AppNavigation.Tab.home)
            SessionsScreen()
                .tabItem { Label("Sessions", systemImage: "clock") }
                .tag(AppNavigation.Tab.sessions)
            SettingsScreen()
                .tabItem { Label("Settings", systemImage: "gear") }
                .tag(AppNavigation.Tab.settings)
        }
        // In-app messages, usable from any tab: Toast.show(...)
        .toastHost()
    }
}

#Preview {
    TabsLayout()
}
