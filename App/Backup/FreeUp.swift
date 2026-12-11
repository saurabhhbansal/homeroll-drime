import SwiftUI

struct FreeUpSection: View {
    @State private var store = BackupEngine.library
    @AppStorage("proxy-edge") private var edge = 1440
    @AppStorage("proxy-quality") private var quality = 0.75

    var body: some View {
        Section("iPhone Storage") {
            Picker("Maximum Long Edge", selection: $edge) {
                Text("720 pixels").tag(720)
                Text("1440 pixels").tag(1440)
                Text("2048 pixels").tag(2048)
            }
            Slider(value: $quality, in: 0.35...0.95) { Text("HEIC Quality") }
            Text("Open a verified Drime photo to create an optimized copy. CloudRoll asks separately before removing the full-size original.")
                .font(.footnote).foregroundStyle(.secondary)
            if let status = store.status { Text(status).font(.footnote) }
        }
    }
}
