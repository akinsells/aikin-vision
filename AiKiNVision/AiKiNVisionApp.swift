import SwiftUI
import MWDATCore

@main
struct AiKiNVisionApp: App {
    @StateObject private var glasses = GlassesManager()
    init() { try? Wearables.configure() }
    var body: some Scene {
        WindowGroup { ContentView().environmentObject(glasses) }
    }
}
