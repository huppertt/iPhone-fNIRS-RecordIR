import SwiftUI
import SwiftData

@main struct MyApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .modelContainer(for: [
            ParticipantProfile.self,
            ParticipantSession.self,
            RecordingSession.self,
        ])
    }
}
