import SwiftUI

struct ContentView: View {
    @EnvironmentObject var glasses: GlassesManager
    @State private var key = UserDefaults.standard.string(forKey: "bridgeKey") ?? ""
    var body: some View {
        VStack(spacing: 16) {
            Text("AiKiN Vision Bridge").font(.title2).bold()
            Text(glasses.status).foregroundStyle(.secondary)
            SecureField("Bridge key", text: $key)
                .textFieldStyle(.roundedBorder)
                .onChange(of: key) { UserDefaults.standard.set(key, forKey: "bridgeKey") }
            Button("Register glasses") { Task { await glasses.register() } }
            Button("Start streaming") { Task { await glasses.start() } }
            Button("Stop") { glasses.stop() }
            if !glasses.lensText.isEmpty {
                Text("In lens: \(glasses.lensText)").font(.footnote)
            }
        }.padding()
    }
}
