import SwiftUI
import UserNotifications

/// How this iPhone is connected to Drime, for the screens – and what has to happen when that changes.
@MainActor @Observable
final class DrimeConnection {
    static let shared = DrimeConnection()

    private(set) var connected = DrimeAPI.shared.isConnected
    /// With "Sign in with Drime" (else with an access token)
    private(set) var signedIn = DrimeAPI.shared.signedIn
    /// Drime ended the sign-in: backup rests, everything on this iPhone stays as it is until the user signs in again.
    private(set) var needsReconnect = DrimeAPI.shared.needsReconnect

    private static let toldKey = "drime.reconnect.told"

    /// Once at launch, before anything talks to Drime.
    static func install() {
        _ = BackupPlace.shared   // tells `DrimeAPI` which workspaces the backup is in
        _ = shared   // knows how it stood, so that a sign-in ending later is noticed as news
        let oauth = DrimeAPI.shared.oauth
        oauth.hold = {
            // iOS must not suspend the app between Drime's answer and the Keychain
            let time = await BackgroundTime.begin("sign-in")
            return { Task { @MainActor in time.end() } }
        }
        oauth.changed = { Task { @MainActor in shared.refresh() } }
        Task { await DrimeAPI.shared.finishEnding() }
    }

    /// Tokens or connection changed.
    func refresh() {
        let api = DrimeAPI.shared
        let was = needsReconnect
        connected = api.isConnected; signedIn = api.signedIn; needsReconnect = api.needsReconnect
        WidgetFeeder.syncAccess()   // the share extension must not keep a token that has ended
        if needsReconnect, !was {
            Log.note("drime: the sign-in ended, waiting for a new one")
            BackupEngine.shared.schedule()   // nothing to wake up for
            Task { await self.tell() }
        }
        if connected { UserDefaults.standard.removeObject(forKey: Self.toldKey) }
    }

    /// One notification per ended sign-in, only if notifications are allowed anyway and nobody is looking at the app.
    private func tell() async {
        guard UIApplication.shared.applicationState != .active, !UserDefaults.standard.bool(forKey: Self.toldKey) else { return }
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        guard status == .authorized || status == .provisional else { return }
        UserDefaults.standard.set(true, forKey: Self.toldKey)
        let c = UNMutableNotificationContent()
        c.title = String(localized: "Reconnect Drime")
        c.body = String(localized: "Backup is waiting. Sign in to Drime again under Backup. Nothing was lost.")
        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "drime-reconnect", content: c, trigger: nil))
    }

    // MARK: Connecting

    enum Problem: LocalizedError {
        case otherAccount, unknownAccount, keychain
        case missing([String])
        var errorDescription: String? {
            switch self {
            case .otherAccount:
                String(localized: "This is another Drime account than the one your library is backed up to, so nothing was changed. To switch accounts, disconnect Drime first (tap your picture in Collections).")
            case .unknownAccount:
                String(localized: "Drime could not confirm that this is the account your library is backed up to, so nothing was changed. Disconnect Drime first (tap your picture in Collections), then connect again.")
            case .keychain: String(localized: "The sign-in could not be saved in this iPhone’s Keychain. Please try again.")
            case .missing(let scopes):
                String(localized: "Backup needs permission to \(Self.words(scopes)). Sign in again and leave that switched on.")
            }
        }
        private static func words(_ scopes: [String]) -> String {
            scopes.map { $0 == "folders.write" ? String(localized: "create and organise folders") : String(localized: "create and edit files") }
                .formatted(.list(type: .and))
        }
    }

    /// The whole sign-in. What this iPhone knows (ledger, previews, analysis, people) is never touched: with the same
    /// account it stays true, with another one nothing is connected.
    /// Returns whether an access token was replaced, which can now be deleted in Drime.
    /// `workspaces`: to see them, too. Who allowed that once is asked for it again with every later sign-in.
    func signIn(workspaces: Bool = false) async throws -> Bool {
        let api = DrimeAPI.shared
        let had = api.oauth.scope.map { DrimeOAuth.missing([DrimeOAuth.workspaces], in: $0).isEmpty } ?? false
        var tokens = try await DrimeSignIn().run(workspaces: workspaces || had, must: workspaces)
        do {
            let missing = DrimeOAuth.missing(DrimeOAuth.needed, in: tokens.scope)
            guard missing.isEmpty else { throw Problem.missing(missing) }
            let account = try await api.me(token: tokens.access)
            try await check(account)
            tokens.account = account.id
            let hadToken = api.isConnected && !api.signedIn
            guard api.connect(tokens) else { throw Problem.keychain }
            finish(account)
            return hadToken
        } catch {
            // Only this access token: ending the refresh token would sign out this account's other devices too.
            let t = tokens
            Task.detached { _ = try? await DrimeAPI.form(DrimeOAuth.revokeURL, [("token", t.access), ("client_id", t.client)]) }
            throw error
        }
    }

    /// With a personal access token.
    func use(token: String) async throws {
        let account = try await DrimeAPI.shared.me(token: token)
        if needsReconnect { try await check(account) }
        else if let known = DrimeAccountStore.account?.id, known > 0, known != account.id, !Ledger.shared.records.isEmpty {
            throw Problem.otherAccount   // its photos would count as backed up in this one
        }
        DrimeAPI.shared.setToken(token)
        finish(account)
    }

    private func check(_ new: DrimeAccount) async throws {
        var known = DrimeAccountStore.account?.id
        let library = !Ledger.shared.records.isEmpty || !Ledger.shared.cloud.isEmpty
        // connected by an early version that did not note the account: ask with the token there is
        if known ?? 0 <= 0, library, DrimeAPI.shared.isConnected { known = try? await DrimeAPI.shared.me().id }
        switch OAuthRules.account(known: known, new: new.id, hasLibrary: library) {
        case .same, .first: return
        case .other: throw Problem.otherAccount
        case .unknown: throw Problem.unknownAccount
        }
    }

    private func finish(_ account: DrimeAccount) {
        DrimeAccountStore.account = account
        DrimeLayout.shared.reset()
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["drime-reconnect"])
        refresh()
        BackupEngine.shared.schedule()
        Task { await ShareInboxSender.shared.send() }
    }
}
