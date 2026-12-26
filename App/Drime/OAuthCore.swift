import Foundation

/// "Sign in with Drime" (OAuth 2 with PKCE, https://docs.drime.cloud/oauth). Everything in this file is Foundation only
/// and runs in scripts/check-oauth.swift: addresses, the callback, Drime's answers, and when a token is renewed.
enum DrimeOAuth {
    /// The client ID of the app registered at https://app.drime.cloud/developers (public client, no secret).
    /// The one place to put it. Empty: no sign-in is offered, only the access token, and nothing here ever runs.
    static let registeredClientID = "phot_1dfbee010e640e3a"

    static var clientID: String {
        #if DEBUG
        if let id = ProcessInfo.processInfo.environment["DRIME_OAUTH_CLIENT_ID"] { return id }
        #endif
        return registeredClientID
    }
    static var available: Bool { !clientID.isEmpty }

    static let authorizeURL = URL(string: "https://app.drime.cloud/oauth/authorize")!
    static let tokenURL = URL(string: "https://app.drime.cloud/oauth/token")!
    static let revokeURL = URL(string: "https://app.drime.cloud/oauth/revoke")!

    /// Registered at Drime as "http://127.0.0.1/oauth/callback"; Drime ignores the port of 127.0.0.1.
    static let callbackPath = "/oauth/callback"
    static func redirect(port: UInt16) -> String { "http://127.0.0.1:\(port)\(callbackPath)" }
    /// Where the sign-in page is sent at the end, so that it closes by itself. Carries nothing.
    static let doneScheme = "fotos"
    static let doneURL = "fotos://drime-connected"

    /// Without these there is no backup.
    static let needed = ["files.write", "folders.write"]
    /// Shared albums (inviting people), the storage, the workspaces. The app works without them.
    static let optional = ["sharing.write", storage, workspaces]
    /// How much of the Drime storage is used (`user/space-usage`)
    static let storage = "analytics.read"
    /// The list of workspaces, for a backup folder in one of them
    static let workspaces = "workspaces.read"
    static var scopes: [String] { needed + optional }
    /// What to ask for, one after the other, as long as Drime answers `invalid_scope`: a permission that is not ticked for this
    /// application at Drime (Developers → Permissions) must not keep anybody from signing in.
    static var attempts: [[String]] {
        [[], [workspaces], [storage], [workspaces, storage]].map { without in scopes.filter { !without.contains($0) } }
    }

    /// What is missing of `wanted`. A `.write` scope brings its `.read`.
    static func missing(_ wanted: [String], in granted: String) -> [String] {
        let have = Set(granted.split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init))
        return wanted.filter { w in
            !have.contains(w) && !(w.hasSuffix(".read") && have.contains(w.dropLast(5) + ".write"))
        }
    }

    static func authorize(client: String, redirect: String, state: String, challenge: String, scopes: [String] = DrimeOAuth.scopes) -> URL {
        form(authorizeURL, [("client_id", client), ("redirect_uri", redirect), ("response_type", "code"),
                            ("scope", scopes.joined(separator: " ")), ("state", state),
                            ("code_challenge", challenge), ("code_challenge_method", "S256")])
    }

    private static func form(_ base: URL, _ fields: [(String, String)]) -> URL {
        URL(string: base.absoluteString + "?" + encode(fields))!
    }

    /// application/x-www-form-urlencoded; only unreserved characters stay as they are.
    static func encode(_ fields: [(String, String)]) -> String {
        let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        func esc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: plain) ?? "" }
        return fields.map { esc($0.0) + "=" + esc($0.1) }.joined(separator: "&")
    }

    /// `count` random bytes from the system's generator (cryptographically secure on Apple platforms) as base64url.
    static func random(_ count: Int = 32) -> String {
        var g = SystemRandomNumberGenerator()
        return base64url(Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &g) }))
    }

    static func base64url(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// S256. The hash is handed in because CryptoKit is missing on Linux.
    static func challenge(_ verifier: String, sha256: (Data) -> Data) -> String { base64url(sha256(Data(verifier.utf8))) }
}

// MARK: - The callback

/// What the provider sent back through the browser.
enum OAuthCallback: Equatable, Sendable {
    case code(String)
    /// `error` and `error_description`
    case refused(String, String)
}

/// Reads what arrives on 127.0.0.1 and lets exactly one answer through: right path, right state, once.
struct OAuthGate {
    let state: String
    private(set) var answered = false

    init(state: String) { self.state = state }

    enum Head: Equatable {
        case incomplete, invalid
        case request(method: String, target: String)
    }

    /// The first line of an HTTP request, once its header has arrived completely (at most 16 KB).
    static func head(_ d: Data) -> Head {
        // a TLS greeting (a browser trying https first) or anything else that is no HTTP request
        guard let first = d.first else { return .incomplete }
        guard first >= 65, first <= 90 else { return .invalid }
        guard let end = d.range(of: Data("\r\n\r\n".utf8)) else { return d.count < 16_384 ? .incomplete : .invalid }
        guard let line = String(data: d[d.startIndex..<end.lowerBound], encoding: .utf8)?.components(separatedBy: "\r\n").first else { return .invalid }
        let parts = line.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1."), parts[1].hasPrefix("/") else { return .invalid }
        return .request(method: parts[0], target: parts[1])
    }

    /// The answer for the browser, and the result if this was the one valid callback.
    mutating func receive(method: String, target: String) -> (reply: Data, result: OAuthCallback?) {
        guard method == "GET", let c = URLComponents(string: "http://127.0.0.1" + target), c.path == DrimeOAuth.callbackPath else {
            return (Self.page(404, "Not Found", "Nothing here."), nil)
        }
        var q: [String: String] = [:]
        for i in c.percentEncodedQueryItems ?? [] {
            // a repeated field is no answer of Drime's
            guard q[i.name] == nil else { return (Self.page(400, "Bad Request", "This is not a valid answer."), nil) }
            q[i.name] = i.value ?? ""
        }
        func value(_ k: String) -> String? {
            q[k]?.replacingOccurrences(of: "+", with: "%20").removingPercentEncoding.flatMap { $0.isEmpty ? nil : $0 }
        }
        guard let s = value("state"), Self.same(s, state) else {
            return (Self.page(400, "Bad Request", "This answer does not belong to this sign-in. Start again in the app."), nil)
        }
        guard !answered else { return (Self.page(200, "OK", "You can close this page and return to the app."), nil) }
        let result: OAuthCallback
        if let e = value("error") { result = .refused(e, value("error_description") ?? "") }
        // the code itself: a "+" in it would be a plus sign, not a space
        else if let code = q["code"]?.removingPercentEncoding, !code.isEmpty { result = .code(code) }
        else { return (Self.page(400, "Bad Request", "This is not a valid answer."), nil) }
        answered = true
        return (Self.page(302, "Found", "Done. You can close this page and return to the app.", location: DrimeOAuth.doneURL), result)
    }

    /// Compares without stopping at the first difference.
    static func same(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x, y).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// Small and readable, in case the page does not close by itself. Never repeats anything it was sent.
    private static func page(_ status: Int, _ reason: String, _ text: String, location: String? = nil) -> Data {
        let link = location.map { "<p><a href=\"\($0)\">Return to the app</a></p>" } ?? ""
        let body = "<!doctype html><html lang=\"en\"><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width\">"
            + "<title>Photos</title><body style=\"font:17px -apple-system,sans-serif;margin:3em 1.5em;text-align:center\"><p>\(text)</p>\(link)</body></html>"
        var head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\n"
            + "Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n"
        if let location { head += "Location: \(location)\r\n" }
        return Data((head + "\r\n" + body).utf8)
    }
}

// MARK: - Tokens

/// One Keychain item holds all of it, so the new refresh token replaces the old one in a single write.
/// New fields must be Optional.
struct OAuthTokens: Codable, Equatable, Sendable {
    var access: String
    var refresh: String
    var expires: Date
    /// What the user really allowed (they can untick things)
    var scope: String
    var client: String
    /// `users/me` id these tokens belong to
    var account: Int64?
    /// Drime ended the authorization: only signing in again helps. The tokens are blank then.
    var ended: Bool?
}

enum OAuthFailure: Error, Equatable {
    /// invalid_grant: the code or refresh token is no good any more
    case ended
    /// Drime refuses the app itself (wrong or suspended client): `error`
    case client(String)
    /// 429, 5xx, a proxy's page … try again later (HTTP status, 0 = unreadable)
    case temporary(Int)
    /// No sign-in on this iPhone
    case none
}

enum OAuthReply {
    /// Drime's answer from the token endpoint. `old` is the pair it replaces (a refresh).
    static func tokens(_ status: Int, _ d: Data, now: Date, client: String, old: OAuthTokens? = nil) throws -> OAuthTokens {
        let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
        guard (200..<300).contains(status) else {
            // Only Drime's own words end a sign-in. A captive portal or proxy answers without them.
            guard (400..<500).contains(status), status != 429, status != 408, let e = o?["error"] as? String else { throw OAuthFailure.temporary(status) }
            if e == "invalid_grant" { throw OAuthFailure.ended }
            if e == "server_error" || e == "temporarily_unavailable" { throw OAuthFailure.temporary(status) }
            throw OAuthFailure.client(e)
        }
        guard let o, let access = o["access_token"] as? String, !access.isEmpty,
              let refresh = (o["refresh_token"] as? String).flatMap({ $0.isEmpty ? nil : $0 }) ?? old?.refresh else { throw OAuthFailure.temporary(0) }
        let seconds = (o["expires_in"] as? NSNumber)?.doubleValue ?? (o["expires_in"] as? String).flatMap(Double.init) ?? 3600
        return OAuthTokens(access: access, refresh: refresh, expires: now.addingTimeInterval(max(0, seconds)),
                           scope: o["scope"] as? String ?? old?.scope ?? DrimeOAuth.scopes.joined(separator: " "),
                           client: client, account: old?.account, ended: nil)
    }
}

/// The tokens of this iPhone and their renewal. One per process; only the app has one (never the share extension).
///
/// A refresh retires both old tokens at Drime at once, and a refresh token sent twice ends the whole authorization. So:
/// - One renewal at a time. Everybody who needs a token meanwhile waits for the same one, also if whoever asked first gave up.
/// - The answer is stored first and used afterwards.
/// - A renewal whose answer got lost (app killed, connection dropped) is repeated with the old refresh token. If Drime
///   never saw the first request, that works. If it did, the new pair is lost anyway and Drime answers `invalid_grant`:
///   the user signs in again ("Reconnect Drime"). Nothing else can happen, and nothing else is touched.
final class OAuthKeeper: @unchecked Sendable {
    enum Loaded { case tokens(OAuthTokens), none
        /// The Keychain cannot be read now (before the first unlock): ask again later
        case locked }

    struct Store: @unchecked Sendable {
        var load: () -> Loaded
        var save: (OAuthTokens) -> Bool
        var remove: () -> Void
    }
    /// POST with these form fields; HTTP status and body. Throws only when no answer arrived.
    typealias Post = @Sendable (_ url: URL, _ fields: [(String, String)]) async throws -> (Int, Data)

    enum State: Equatable { case none, usable(String), ended }

    /// Renewed this long before the end
    static let margin: TimeInterval = 300
    /// After Drime refused the app itself: not asked again for this long
    static let clientPause: TimeInterval = 3600

    private let store: Store
    private let post: Post
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var tokens: OAuthTokens?
    private var known = false          // `tokens` is what the store holds (or nothing)
    private var unsaved = false
    private var epoch = 0              // grows with every sign-in and disconnect
    private var disconnected = Set<Int>()
    private var running: Task<OAuthTokens, Error>?
    private var pausedUntil = Date.distantPast

    /// Tokens were renewed, replaced, ended or removed
    var changed: (@Sendable () -> Void)?
    /// Keeps the app awake while a renewal is under way; returns what ends that
    var hold: (@Sendable () async -> (@Sendable () -> Void))?

    init(store: Store, now: @escaping @Sendable () -> Date = { Date() }, post: @escaping Post) {
        self.store = store; self.now = now; self.post = post
    }

    /// Inside the lock.
    private func current() -> OAuthTokens? {
        if !known {
            switch store.load() {
            case .tokens(let t): tokens = t; known = true
            case .none: tokens = nil; known = true
            case .locked: return nil
            }
        }
        if unsaved, let tokens, store.save(tokens) { unsaved = false }
        return tokens
    }

    var state: State {
        lock.withLock {
            guard let t = current() else { return .none }
            return t.ended == true || (pausedUntil > now() && t.expires <= now()) ? .ended : .usable(t.access)
        }
    }
    var account: Int64? { lock.withLock { current()?.account } }
    var scope: String? { lock.withLock { current()?.scope } }
    var expires: Date? { lock.withLock { current()?.expires } }

    /// A token that lasts at least `life` more seconds, renewed if needed. Without a connection the old one is still
    /// handed out while it is valid.
    func valid(for life: TimeInterval = OAuthKeeper.margin) async throws -> String {
        guard let t = lock.withLock({ current() }) else { throw OAuthFailure.none }
        guard t.ended != true else { throw OAuthFailure.ended }
        let left = t.expires.timeIntervalSince(now())
        if left > life { return t.access }
        do { return try await renewed(from: t.access).access } catch {
            if left > 10, (error as? OAuthFailure) != .ended, lock.withLock({ current()?.access == t.access }) { return t.access }
            throw error
        }
    }

    /// Drime answered 401 to `failed`: the token to try next. Renews only if nobody has meanwhile.
    func after(failed: String) async throws -> String { try await renewed(from: failed).access }

    private func renewed(from old: String) async throws -> OAuthTokens {
        let task: Task<OAuthTokens, Error>? = try lock.withLock {
            guard let t = current() else { throw OAuthFailure.none }
            guard t.ended != true else { throw OAuthFailure.ended }
            if t.access != old { return nil }        // renewed since the caller looked
            if let running { return running }
            guard pausedUntil <= now() else { throw OAuthFailure.client("paused") }
            let mine = epoch
            // detached: a caller that is cancelled must not cancel it for the others
            let new = Task.detached { try await self.renew(t, mine) }
            running = new
            return new
        }
        if let task { return try await task.value }
        guard let t = lock.withLock({ current() }) else { throw OAuthFailure.none }
        return t
    }

    private func renew(_ old: OAuthTokens, _ mine: Int) async throws -> OAuthTokens {
        let release = await hold?()
        defer { release?() }
        do {
            let (status, d) = try await post(DrimeOAuth.tokenURL, [("grant_type", "refresh_token"), ("refresh_token", old.refresh),
                                                                    ("client_id", old.client)])
            let new = try OAuthReply.tokens(status, d, now: now(), client: old.client, old: old)
            let (mineStill, orphan) = lock.withLock { () -> (Bool, Bool) in
                guard epoch == mine else { return (false, disconnected.contains(mine)) }
                // stored before anybody gets to use it; if the Keychain refuses, `current` tries again
                unsaved = !store.save(new)
                tokens = new; known = true; running = nil
                return (true, false)
            }
            guard mineStill else {
                // disconnected meanwhile: this fresh pair must not stay alive at Drime
                if orphan { _ = try? await post(DrimeOAuth.revokeURL, [("token", new.refresh), ("client_id", new.client)]) }
                throw OAuthFailure.none
            }
            changed?()
            return new
        } catch {
            let told = lock.withLock { () -> Bool in
                guard epoch == mine else { return false }
                running = nil
                switch error as? OAuthFailure {
                case .ended:
                    let t = OAuthTokens(access: "", refresh: "", expires: .distantPast, scope: old.scope, client: old.client,
                                        account: old.account, ended: true)
                    unsaved = !store.save(t); tokens = t; known = true
                    return true
                case .client:
                    pausedUntil = now().addingTimeInterval(Self.clientPause)
                    return true
                default: return false
                }
            }
            if told { changed?() }
            throw error
        }
    }

    /// A new sign-in. false: the Keychain refused it, and what was there before still counts.
    func replace(_ t: OAuthTokens) -> Bool {
        let ok = lock.withLock { () -> Bool in
            guard store.save(t) else { return false }
            epoch += 1; tokens = t; known = true; unsaved = false; running = nil; pausedUntil = .distantPast
            return true
        }
        if ok { changed?() }
        return ok
    }

    /// Forgets the tokens on this iPhone. Returns what is to be revoked at Drime (nil: nothing, or already ended).
    func remove(disconnecting: Bool) -> OAuthTokens? {
        let old = lock.withLock { () -> OAuthTokens? in
            let old = current()
            if disconnecting { disconnected.insert(epoch) }
            epoch += 1
            store.remove()
            tokens = nil; known = true; unsaved = false; running = nil; pausedUntil = .distantPast
            return old
        }
        changed?()
        return old.flatMap { $0.ended == true ? nil : $0 }
    }
}

// MARK: - Accounts and uploads

enum OAuthRules {
    enum Account: Equatable { case same, first, other, unknown }

    /// May the account that just signed in take over what the app knows? Everything in the ledger ("this photo is in
    /// Drime") is about one account; with another one it would be false.
    static func account(known: Int64?, new: Int64, hasLibrary: Bool) -> Account {
        guard let known, known > 0 else { return hasLibrary ? .unknown : .first }
        return known == new ? .same : .other
    }

    enum Outcome: Equatable {
        case done
        /// Prepare it anew and let iOS send it again
        case again
        /// Not a failure: the item just stays due, nothing is noted against it
        case takeBack
        case failed
    }

    /// An upload iOS sent on its own, maybe hours after it was prepared. `presigned`: straight to Drime's storage with
    /// an address that is good for an hour; else with a bearer token in its header. `oauth`: how the app is connected now.
    static func outcome(status: Int, presigned: Bool, oauth: Bool, tries: Int) -> Outcome {
        if (200..<300).contains(status) { return .done }
        if presigned {
            // the storage refuses an address that ran out (400, 401 or 403, depending on the provider)
            if [400, 401, 403].contains(status) { return tries < 3 ? .again : .takeBack }
            if status == 408 || status == 429 || status >= 500 { return .takeBack }
            return .failed
        }
        return status == 401 && oauth ? .takeBack : .failed
    }
}
