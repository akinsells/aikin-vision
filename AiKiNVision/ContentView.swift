import SwiftUI

struct ContentView: View {
  var manager: GlassesManager

  @AppStorage("bridgeKey") private var bridgeKey: String = ""
  @AppStorage("bridgeBase") private var bridgeBase: String = "https://vision.smarternotharder.ai"

  var body: some View {
    NavigationStack {
      List {
        Section("Glasses") {
          LabeledContent("Registration", value: registrationText)
          LabeledContent("Device active", value: manager.hasActiveDevice ? "yes" : "no")
          LabeledContent("Session", value: manager.sessionStateText)
          LabeledContent("Camera stream", value: manager.streamStateText)
          LabeledContent("Camera permission", value: manager.cameraPermissionText)
          LabeledContent("Lens display", value: manager.displayStateText)
          Button("Connect glasses") { manager.connectGlasses() }
          Button("Start vision session") { manager.startSession() }
          Button("End session", role: .destructive) { manager.endSession() }
        }

        Section("What AiKiN sees") {
          if let image = manager.previewImage {
            Image(uiImage: image)
              .resizable()
              .scaledToFit()
              .frame(maxHeight: 220)
          } else {
            Text("No frames yet. Start a session with the glasses on.")
              .foregroundStyle(.secondary)
          }
          LabeledContent("Frames received", value: "\(manager.framesReceived)")
          LabeledContent("Frames sent", value: "\(manager.framesSent)")
          if let age = manager.bridgeFrameAge {
            LabeledContent("Bridge frame age", value: String(format: "%.1f s", age))
          }
        }

        if !manager.lastErrorText.isEmpty {
          Section("Last error") {
            Text(manager.lastErrorText)
              .foregroundStyle(.red)
          }
        }

        Section("In your lens") {
          Text(manager.lensText.isEmpty ? "Nothing yet." : manager.lensText)
        }

        Section("Bridge settings") {
          SecureField("Bridge key", text: $bridgeKey)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
          TextField("Bridge address", text: $bridgeBase)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.URL)
          Text("Paste the bridge key once. It stays on this phone and is never in the app code.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      }
      .navigationTitle("AiKiN Vision")
      .alert("Something went wrong", isPresented: Bindable(manager).showError) {
        Button("OK") { manager.showError = false }
      } message: {
        Text(manager.errorMessage)
      }
    }
  }

  private var registrationText: String {
    switch manager.registrationState {
    case .registered: return "registered"
    case .registering: return "registering"
    case .available: return "available"
    case .unavailable: return "unavailable"
    default: return "not registered"
    }
  }
}
