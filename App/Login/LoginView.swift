import SwiftUI

struct LoginView: View {
    @Environment(AppModel.self) private var app
    @State private var store = BackupEngine.library

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color.loginTop, Color.appBackground], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            VStack(spacing: 18) {
                Spacer()
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 64)).symbolRenderingMode(.multicolor)
                Text("CloudRoll").font(.system(size: 40, weight: .bold))
                Text("Your HomeRoll library, backed up to Drime.").foregroundStyle(.secondary)
                Button("Open Library") { app.loggedIn = true }
                    .buttonStyle(.glassProminent)
                Spacer()
            }
            .frame(maxWidth: 520)
            .padding(.horizontal, 28)
        }
    }
}
