import RemoteAgyCore
import SwiftUI

@main
struct RemoteAgyApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var store = RemoteAgyStore()
    @State private var hasCredentials = KeychainStore.loadCredentials() != nil

    var body: some Scene {
        WindowGroup {
            RootView(store: store, hasCredentials: $hasCredentials)
                .task {
                    if let creds = KeychainStore.loadCredentials() {
                        await store.connect(baseURLString: creds.serverURL, token: creds.token)
                    }
                }
                .onChange(of: scenePhase) { _, newPhase in
                    if newPhase == .active, KeychainStore.loadCredentials() != nil {
                        store.reconnectIfNeeded()
                    }
                }
        }
    }
}
