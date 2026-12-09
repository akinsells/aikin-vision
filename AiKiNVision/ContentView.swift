import SwiftUI

struct ContentView: View {
  var manager: GlassesManager
  @Environment(\.scenePhase) private var scenePhase

  @AppStorage("bridgeKey") private var bridgeKey: String = ""
  @AppStorage("bridgeBase") private var bridgeBase: String = "https://vision.smarternotharder.ai"
  @AppStorage("sendFps") private var sendFps: Int = 1
  @AppStorage("showCameraInLens") private var showCameraInLens: Bool = true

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
          LabeledContent("App state", value: manager.backgroundStateText)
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
          LabeledContent("Stream restarts", value: "\(manager.streamRestarts)")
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

        Section("Talk to AiKiN") {
          LabeledContent("Voice", value: manager.voiceStateText)
          Toggle("Hands-free listening", isOn: Binding(
            get: { manager.handsFreeVoice },
            set: { manager.setHandsFreeVoice($0) }
          ))
          Button("Hold to talk") {}
            .onLongPressGesture(
              minimumDuration: 0.15,
              pressing: { pressing in
                if pressing {
                  manager.beginPushToTalk()
                } else {
                  manager.endPushToTalk()
                }
              },
              perform: {}
            )
          if !manager.lastReplyText.isEmpty {
            Text(manager.lastReplyText)
              .font(.callout)
          }
          Text("Hands-free: just speak, pause, and AiKiN answers in your lens and out loud. Or hold the button and talk. On a live Muse call, the call owns the mic: this pauses and resumes after, and the camera keeps streaming either way.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }

        Section("In your lens") {
          Text(manager.lensText.isEmpty ? "Nothing yet." : manager.lensText)
        }

        Section("Stream settings") {
          Picker("Frames to AiKiN per second", selection: $sendFps) {
            Text("1").tag(1)
            Text("2").tag(2)
            Text("5").tag(5)
            Text("15").tag(15)
          }
          Toggle("Show camera in lens", isOn: $showCameraInLens)
          Text("Lower is gentler on Bluetooth and battery. Changes apply right away, no restart needed.")
            .font(.footnote)
            .foregroundStyle(.secondary)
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
      .onChange(of: scenePhase) { _, phase in
        manager.scenePhaseChanged(isBackground: phase == .background)
      }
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
