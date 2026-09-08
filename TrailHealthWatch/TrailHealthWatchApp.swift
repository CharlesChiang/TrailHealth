import SwiftUI
import ComposableArchitecture

@main
struct TrailHealthWatchApp: App {
    /// One store for the life of the app. A hike must survive the view being torn down
    /// when the wrist drops, so the store cannot live in the view.
    @State private var store = Store(initialState: WatchRecordFeature.State()) {
        WatchRecordFeature()
    }

    var body: some Scene {
        WindowGroup {
            WatchRecordView(store: store)
        }
    }
}
