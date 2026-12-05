import SwiftUI

@main
struct ConeOfSilenceApp: App {
    @StateObject private var engine = IntercomEngine()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(engine)
        }
    }
}
