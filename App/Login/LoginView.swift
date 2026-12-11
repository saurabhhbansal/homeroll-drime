import SwiftUI

/// Connect Drime: one personal access token, kept in the iPhone's Keychain. There is no account or password in the
/// app – your library works without it, backup needs it.
struct DrimeConnectForm: View {
    var onConnected: () -> Void = {}
    @State private var token = ""
    @State private var busy = false
    @State private var error: String?
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Image(systemName: "key.horizontal").frame(width: 24).foregroundStyle(.secondary)
                SecureField(String(localized: "Drime access token"), text: $token)
                    .textContentType(.password).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .submitLabel(.go).onSubmit { Task { await connect() } }
                if token.isEmpty {
                    Button { if let s = UIPasteboard.general.string { token = s } } label: {
                        Image(systemName: "doc.on.clipboard")
                    }
                    .accessibilityLabel(String(localized: "Paste"))
                }
            }
            .padding(.horizontal, 18).frame(height: 54)
            .glassEffect(.regular, in: .capsule)
            if let error { Text(error).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center) }
            Button { Task { await connect() } } label: {
                Group { if busy { ProgressView() } else { Text(String(localized: "Connect Drime")).font(.headline) } }
                    .frame(maxWidth: .infinity, minHeight: 50)
            }
            .buttonStyle(.glassProminent)
            .disabled(busy || token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button(String(localized: "Create a token in Drime: Settings → Developers")) {
                openURL(URL(string: "https://app.drime.cloud/account-settings#developers")!)
            }
            .font(.footnote)
        }
    }

    private func connect() async {
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        busy = true; error = nil; defer { busy = false }
        do {
            let account = try await DrimeAPI.shared.me(token: t)
            DrimeAPI.shared.setToken(t)
            DrimeAccountStore.account = account
            DrimeLayout.shared.reset()
            token = ""
            onConnected()
        } catch {
            self.error = (error as? DrimeError) == .http(401, "") || "\(error)".contains("401")
                ? String(localized: "Drime did not accept this token.") : error.localizedDescription
        }
    }
}

/// Only shown if the app was disconnected and the library is not available yet (kept for the app's root switch).
struct LoginView: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        ZStack {
            LinearGradient(colors: [Color.loginTop, Color.appBackground], startPoint: .top, endPoint: .bottom).ignoresSafeArea()
            VStack(spacing: 18) {
                Spacer()
                Image(systemName: "photo.on.rectangle.angled").font(.system(size: 64)).symbolRenderingMode(.multicolor)
                Text(String(localized: "Photos")).font(.system(size: 40, weight: .bold))
                Text(String(localized: "Your library, backed up to Drime")).foregroundStyle(.secondary)
                DrimeConnectForm { app.loggedIn = true }.padding(.top, 20)
                Button(String(localized: "Not now")) { app.loggedIn = true }.padding(.top, 4)
                Spacer(); Spacer()
            }
            .frame(maxWidth: 520)
            .padding(.horizontal, 28)
        }
    }
}
