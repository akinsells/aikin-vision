import MWDATCore
import SwiftUI

@main
struct AiKiNVisionApp: App {
  @State private var manager: GlassesManager

  init() {
    do {
      try Wearables.configure()
    } catch {
      NSLog("[AiKiNVision] Failed to configure Wearables SDK: \(error)")
    }
    _manager = State(wrappedValue: GlassesManager(wearables: Wearables.shared))
  }

  var body: some Scene {
    WindowGroup {
      ContentView(manager: manager)
        // Handle callback URLs from the Meta AI app. Essential for completing
        // DAT registration and permission flows.
        .onOpenURL { url in
          guard
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            components.queryItems?.contains(where: { $0.name == "metaWearablesAction" }) == true
          else {
            return
          }
          Task {
            do {
              _ = try await Wearables.shared.handleUrl(url)
            } catch {
              manager.reportError(error.localizedDescription)
            }
          }
        }
    }
  }
}
