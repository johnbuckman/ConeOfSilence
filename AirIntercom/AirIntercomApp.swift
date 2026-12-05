import SwiftUI

@main
struct AirIntercomApp: App {
    @StateObject private var engine = IntercomEngine()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(engine)
        }
    }
}
