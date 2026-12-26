// Checks "Sign in with Drime" without Drime: a fake server that is as strict as the real one.
//   swiftc App/Drime/OAuthCore.swift App/Login/OAuthLoopback.swift Shared/ShareInbox.swift scripts/check-oauth.swift -o /tmp/check-oauth && /tmp/check-oauth
// On a Mac it also opens the real listener on 127.0.0.1 and calls it.
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// SHA-256 (FIPS 180-4), only here: Linux has no CryptoKit.
func sha256(_ d: Data) -> Data {
    func primes(_ n: Int) -> [Int] {
        var p: [Int] = [], c = 2
        while p.count < n { if !p.contains(where: { c % $0 == 0 }) { p.append(c) }; c += 1 }
        return p
    }
    func frac(_ v: Double) -> UInt32 { UInt32((v - v.rounded(.down)) * 4_294_967_296) }
    let k = primes(64).map { frac(pow(Double($0), 1.0 / 3)) }
    var h = primes(8).map { frac(Double($0).squareRoot()) }
    func rot(_ x: UInt32, _ n: UInt32) -> UInt32 { x >> n | x << (32 - n) }
    var m = Array(d) + [0x80]
    while m.count % 64 != 56 { m.append(0) }
    m += (0..<8).reversed().map { UInt8(UInt64(d.count * 8) >> (UInt64($0) * 8) & 255) }
    for s in stride(from: 0, to: m.count, by: 64) {
        var w = (0..<16).map { i in (0..<4).reduce(UInt32(0)) { $0 << 8 | UInt32(m[s + i * 4 + $1]) } }
        for i in 16..<64 {
            let a = rot(w[i - 15], 7) ^ rot(w[i - 15], 18) ^ w[i - 15] >> 3, b = rot(w[i - 2], 17) ^ rot(w[i - 2], 19) ^ w[i - 2] >> 10
            w.append(w[i - 16] &+ a &+ w[i - 7] &+ b)
        }
        var v = h
        for i in 0..<64 {
            let e1 = rot(v[4], 6) ^ rot(v[4], 11) ^ rot(v[4], 25), ch = (v[4] & v[5]) ^ (~v[4] & v[6])
            let t1 = v[7] &+ e1 &+ ch &+ k[i] &+ w[i]
            let e0 = rot(v[0], 2) ^ rot(v[0], 13) ^ rot(v[0], 22), mj = (v[0] & v[1]) ^ (v[0] & v[2]) ^ (v[1] & v[2])
            v = [t1 &+ e0 &+ mj, v[0], v[1], v[2], v[3] &+ t1, v[4], v[5], v[6]]
        }
        h = zip(h, v).map { $0 &+ $1 }
    }
    return Data(h.flatMap { x in (0..<4).reversed().map { UInt8(x >> (UInt32($0) * 8) & 255) } })
}

/// Drime's rules: codes once and with the right verifier, refresh tokens rotate, one used twice ends everything.
final class FakeDrime: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    private var refresh: String?, access: String?
    private var used = Set<String>()
    private(set) var refreshes = 0, revoked: [String] = []
    var challenges: [String: String] = [:]
    var scope = DrimeOAuth.scopes.joined(separator: " ")
    /// Answers with this instead, once
    var next: (Int, String)?
    /// Handles the request but the answer never arrives
    var loseAnswer = false
    var offline = false
    var slow = false

    func issue() -> (String, String) { n += 1; access = "a\(n)"; refresh = "r\(n)"; return (access!, refresh!) }
    func start() -> OAuthTokens {
        lock.withLock { let (a, r) = issue(); return OAuthTokens(access: a, refresh: r, expires: .distantPast, scope: scope, client: "app", account: 7) }
    }
    func accepts(_ a: String) -> Bool { lock.withLock { a == access } }

    func post(_ url: URL, _ list: [(String, String)]) async throws -> (Int, Data) {
        if slow { try await Task.sleep(nanoseconds: 60_000_000) }
        return try lock.withLock {
            let f = Dictionary(uniqueKeysWithValues: list)
            if offline { throw URLError(.notConnectedToInternet) }
            if let r = next { next = nil; return (r.0, Data(r.1.utf8)) }
            func fail(_ e: String) -> (Int, Data) { (400, Data("{\"error\":\"\(e)\",\"error_description\":\"x\"}".utf8)) }
            if url == DrimeOAuth.revokeURL { revoked.append(f["token"] ?? ""); access = nil; refresh = nil; return (200, Data()) }
            if f["grant_type"] == "authorization_code" {
                guard let c = challenges.removeValue(forKey: f["code"] ?? ""), DrimeOAuth.challenge(f["code_verifier"] ?? "", sha256: sha256) == c
                else { return fail("invalid_grant") }
            } else {
                refreshes += 1
                let r = f["refresh_token"] ?? ""
                if used.contains(r) { access = nil; refresh = nil; return fail("invalid_grant") }
                guard r == refresh else { return fail("invalid_grant") }
                used.insert(r)
            }
            let (a, r) = issue()
            if loseAnswer { loseAnswer = false; throw URLError(.networkConnectionLost) }
            return (200, Data("{\"access_token\":\"\(a)\",\"token_type\":\"Bearer\",\"expires_in\":3600,\"refresh_token\":\"\(r)\",\"scope\":\"\(scope)\"}".utf8))
        }
    }
}

/// The Keychain: survives the "app" (keeper) that writes to it.
final class FakeKeychain: @unchecked Sendable {
    var item: OAuthTokens?
    var locked = false, full = false
    var log: [String] = []
    var store: OAuthKeeper.Store {
        .init(load: { self.locked ? .locked : self.item.map { .tokens($0) } ?? .none },
              save: { if self.full || self.locked { return false }; self.item = $0; self.log.append($0.refresh); return true },
              remove: { self.item = nil })
    }
}

final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_800_000_000) }

@main struct Check {
    nonisolated(unsafe) static var failures = 0
    static func expect(_ ok: Bool, _ what: String, line: Int = #line) {
        if !ok { failures += 1; print("FAILED line \(line): \(what)") }
    }
    static func thrown<T>(_ f: () async throws -> T) async -> OAuthFailure? {
        do { _ = try await f(); return nil } catch { return error as? OAuthFailure ?? .temporary(-1) }
    }

    static func main() async throws {
        pkce(); callback(); replies(); rules()
        try await exchange()
        try await keeper()
        #if canImport(Network)
        try await listener()
        #endif
        print(failures == 0 ? "sign-in: all checks passed" : "\(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }

    static func pkce() {
        expect(sha256(Data("abc".utf8)).map { String(format: "%02x", $0) }.joined()
               == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "SHA-256")
        // RFC 7636, appendix B
        expect(DrimeOAuth.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", sha256: sha256)
               == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", "S256")
        let v = DrimeOAuth.random(48)
        expect(v.count == 64 && v.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }, "verifier")
        expect(DrimeOAuth.random() != DrimeOAuth.random(), "random")
        let server = DrimeOAuth.authorize(client: "server", redirect: DrimeOAuth.redirect(port: 5000), state: "s", challenge: "c", scopes: ["files.write"]).absoluteString
        expect(server.contains("client_id=server&") && server.contains("&scope=files.write&"), "the user's own server asks for files only")
        let u = DrimeOAuth.authorize(client: "a&b", redirect: DrimeOAuth.redirect(port: 5000), state: "s", challenge: "c").absoluteString
        expect(u == "https://app.drime.cloud/oauth/authorize?client_id=a%26b&redirect_uri=http%3A%2F%2F127.0.0.1%3A5000%2Foauth%2Fcallback"
               + "&response_type=code&scope=files.write%20folders.write%20sharing.write%20analytics.read%20workspaces.read&state=s&code_challenge=c&code_challenge_method=S256", "address")
        #if !DEBUG
        expect(DrimeOAuth.available == !DrimeOAuth.registeredClientID.isEmpty, "off without a client ID")
        #endif
        expect(DrimeOAuth.missing(DrimeOAuth.needed, in: "files.read files.write").elementsEqual(["folders.write"]), "missing scope")
        let tries = DrimeOAuth.attempts
        expect(tries.first == DrimeOAuth.scopes && tries[1] == ["files.write", "folders.write", "sharing.write", "analytics.read"]
               && tries.last == ["files.write", "folders.write", "sharing.write"], "a permission Drime refuses does not end the sign-in")
        expect(DrimeOAuth.missing(["files.read"], in: "files.write").isEmpty, "write brings read")
        expect(DrimeOAuth.missing(["files.write"], in: "files.read") == ["files.write"], "read is not write")
    }

    static func callback() {
        func head(_ s: String) -> OAuthGate.Head { OAuthGate.head(Data(s.utf8)) }
        expect(head("GET /x HTTP/1.1\r\nHost: a\r\n") == .incomplete, "header not complete")
        expect(head("GET /x HTTP/1.1\r\nHost: a\r\n\r\n") == .request(method: "GET", target: "/x"), "request")
        expect(OAuthGate.head(Data([0x16, 3, 1, 2, 0])) == .invalid, "TLS greeting")
        expect(head("GET http://evil/ HTTP/1.1\r\n\r\n") == .invalid, "absolute target")
        expect(head("GET " + String(repeating: "a", count: 20_000)) == .invalid, "endless header")

        var g = OAuthGate(state: "right")
        func ask(_ t: String, _ m: String = "GET") -> (String, OAuthCallback?) {
            let r = g.receive(method: m, target: t)
            return (String(decoding: r.reply, as: UTF8.self), r.result)
        }
        expect(ask("/favicon.ico").1 == nil && ask("/oauth/callback/x?code=c&state=right").1 == nil, "wrong path")
        expect(ask("/oauth/callback?code=c&state=right", "POST").1 == nil, "wrong method")
        for t in ["/oauth/callback?code=c&state=wrong", "/oauth/callback?code=c", "/oauth/callback?code=c&state=", "/oauth/callback?code=c&state=right&state=right",
                  "/oauth/callback?code=c&code=d&state=right", "/oauth/callback?state=right"] {
            let (page, result) = ask(t)
            expect(result == nil && page.hasPrefix("HTTP/1.1 400") && !g.answered, "refused: \(t)")
        }
        let (page, result) = ask("/oauth/callback?code=abc%2Bd%7C1&state=right")
        expect(result == .code("abc+d|1"), "code")
        expect(page.hasPrefix("HTTP/1.1 302") && page.contains("Location: fotos://drime-connected\r\n"), "closes the page")
        expect(!page.contains("abc") && !page.contains("right"), "repeats neither code nor state")
        let (again, second) = ask("/oauth/callback?code=other&state=right")
        expect(second == nil && again.hasPrefix("HTTP/1.1 200"), "a second callback is not accepted")
        var d = OAuthGate(state: "s")
        expect(d.receive(method: "GET", target: "/oauth/callback?error=access_denied&error_description=The+user%20declined&state=s").result
               == .refused("access_denied", "The user declined"), "declined")
        // the length is that of the body
        let parts = page.components(separatedBy: "\r\n\r\n")
        expect(parts.count == 2 && parts[0].contains("Content-Length: \(parts[1].utf8.count)\r\n"), "Content-Length")
    }

    static func replies() {
        let now = Date(timeIntervalSince1970: 0)
        func read(_ s: Int, _ b: String, _ old: OAuthTokens? = nil) -> Result<OAuthTokens, Error> {
            Result { try OAuthReply.tokens(s, Data(b.utf8), now: now, client: "c", old: old) }
        }
        func error(_ s: Int, _ b: String) -> OAuthFailure? { if case .failure(let e) = read(s, b) { return e as? OAuthFailure }; return nil }
        let t = try? read(200, #"{"access_token":"a","refresh_token":"r","expires_in":3600,"scope":"files.read files.write"}"#).get()
        expect(t == OAuthTokens(access: "a", refresh: "r", expires: Date(timeIntervalSince1970: 3600), scope: "files.read files.write", client: "c"), "tokens")
        expect(error(400, #"{"error":"invalid_grant"}"#) == .ended, "ended")
        expect(error(401, #"{"error":"invalid_client"}"#) == .client("invalid_client"), "client")
        expect(error(429, #"{"error":"invalid_grant"}"#) == .temporary(429), "busy")
        expect(error(500, #"{"error":"invalid_grant"}"#) == .temporary(500), "server down")
        expect(error(403, "<html>Hotel Wi-Fi</html>") == .temporary(403), "captive portal")
        expect(error(200, "<html>") == .temporary(0), "not JSON")
    }

    static func rules() {
        typealias R = OAuthRules
        expect(R.account(known: 1, new: 1, hasLibrary: true) == .same, "same account")
        expect(R.account(known: 1, new: 2, hasLibrary: false) == .other, "other account")
        expect(R.account(known: nil, new: 2, hasLibrary: false) == .first, "first account")
        expect(R.account(known: 0, new: 2, hasLibrary: true) == .unknown, "a library of an unknown account")
        func o(_ s: Int, _ presigned: Bool, _ oauth: Bool, _ tries: Int = 0) -> R.Outcome { R.outcome(status: s, presigned: presigned, oauth: oauth, tries: tries) }
        expect(o(200, true, true) == .done && o(201, false, false) == .done, "sent")
        expect(o(403, true, true) == .again && o(403, true, true, 3) == .takeBack, "address ran out")
        expect(o(503, true, true) == .takeBack && o(413, true, true) == .failed, "storage")
        expect(o(401, false, true) == .takeBack, "token died while iOS held the upload")
        expect(o(401, false, false) == .failed && o(422, false, true) == .failed, "a real refusal")
        let now = Date(timeIntervalSince1970: 1000)
        expect(ShareInbox.waits(expires: nil, now: now) == false, "share: access token")
        expect(ShareInbox.waits(expires: 1000 + 600, now: now) == false, "share: token still good")
        expect(ShareInbox.waits(expires: 1000 + 30, now: now) && ShareInbox.waits(expires: 0, now: now), "share: left to the app")
        inbox()
    }

    /// What the share extension leaves for the app.
    static func inbox() {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("inbox-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: dir) }
        let f = fm.temporaryDirectory.appendingPathComponent("shared-\(UUID().uuidString)")
        try? Data("photo".utf8).write(to: f)
        expect(ShareInbox.put(f, name: "a.jpg", created: 5, account: 7, folder: "x/y", in: dir), "put")
        expect(!fm.fileExists(atPath: f.path), "moved")
        // a copy that was cut off has no note yet: not offered
        try? Data("half".utf8).write(to: dir.appendingPathComponent("\(UUID().uuidString).data"))
        let l = ShareInbox.list(in: dir)
        expect(l.count == 1 && l.first?.name == "a.jpg" && l.first?.account == 7, "list")
        if let i = l.first {
            expect((try? Data(contentsOf: ShareInbox.file(i, in: dir))) == Data("photo".utf8), "content")
            ShareInbox.remove(i, in: dir)
            expect(ShareInbox.list(in: dir).isEmpty, "removed")
        }
    }

    static func exchange() async throws {
        let drime = FakeDrime()
        let verifier = DrimeOAuth.random(48)
        drime.challenges = ["code": DrimeOAuth.challenge(verifier, sha256: sha256)]
        func send(_ v: String) async throws -> OAuthTokens {
            let (s, d) = try await drime.post(DrimeOAuth.tokenURL, [("grant_type", "authorization_code"), ("code", "code"), ("code_verifier", v)])
            return try OAuthReply.tokens(s, d, now: Date(), client: "app")
        }
        drime.scope = "files.read files.write"
        let t = try await send(verifier)
        expect(DrimeOAuth.missing(DrimeOAuth.needed, in: t.scope) == ["folders.write"], "fewer scopes than asked")
        expect(await thrown { try await send(verifier) } == .ended, "a code works once")
    }

    static func keeper() async throws {
        let drime = FakeDrime(), chain = FakeKeychain(), clock = Clock()
        func app() -> OAuthKeeper { OAuthKeeper(store: chain.store, now: { clock.now }, post: { try await drime.post($0, $1) }) }
        func wait(_ s: TimeInterval) { clock.now += s }

        // nothing there: no request
        expect(app().state == .none, "no sign-in")
        expect(await thrown { try await app().valid() } == OAuthFailure.none, "no token without a sign-in")
        expect(drime.refreshes == 0, "no request without a sign-in")

        // before the first unlock nothing is known, and nothing is forgotten
        chain.item = drime.start(); chain.locked = true
        var k = app()
        expect(k.state == .none, "locked"); chain.locked = false
        expect(k.state == .usable("a1"), "readable after the unlock")

        // twenty callers at once: one refresh, the same token for all
        drime.slow = true
        let got = try await withThrowingTaskGroup(of: String.self) { g in
            for _ in 0..<20 { g.addTask { [k] in try await k.valid() } }
            var s = Set<String>(); for try await x in g { s.insert(x) }; return s
        }
        expect(got == ["a2"] && drime.refreshes == 1, "one refresh for many callers")
        expect(chain.item?.refresh == "r2" && chain.item?.account == 7, "stored with its account")
        // a caller that gives up does not take the refresh with it
        wait(3400)
        let quitter = Task { [k] in try await k.valid() }
        try await Task.sleep(nanoseconds: 10_000_000); quitter.cancel()
        expect(try await k.valid() == "a3" && drime.refreshes == 2, "cancelled caller")
        drime.slow = false

        // ahead of the end, not all the time
        wait(3000); expect(try await k.valid() == "a3" && drime.refreshes == 2, "still good")
        expect(try await k.valid(for: 1800) == "a4", "a longer life asked for")
        // 401: renewed once; whoever failed with the older token just gets the new one
        expect(try await k.after(failed: "a4") == "a5", "401")
        expect(try await k.after(failed: "a4") == "a5" && drime.refreshes == 4, "401 of an older request")

        // the renewed pair is stored before anybody gets it
        chain.log = []
        wait(3500); let fresh = try await k.valid()
        expect(chain.log == ["r6"] && fresh == "a6", "stored first")

        // no connection: the token is used while it lasts, then the error is the connection's
        drime.offline = true
        wait(3400); expect(try await k.valid() == "a6", "offline, still valid")
        wait(300); expect(await thrown { try await k.valid() } == .temporary(-1), "offline, run out")
        expect(k.state == .usable("a6"), "offline is not signed out"); drime.offline = false
        // a hotel's page or a server error neither
        drime.next = (403, "<html>"); expect(await thrown { try await k.valid() } == .temporary(403), "captive portal")
        drime.next = (503, ""); expect(await thrown { try await k.valid() } == .temporary(503), "server error")
        expect(try await k.valid() == "a7", "goes on afterwards")

        // the Keychain refuses the write: used from memory, written as soon as possible
        chain.full = true; wait(3500)
        expect(try await k.valid() == "a8" && chain.item?.refresh == "r7", "not stored")
        chain.full = false; _ = k.state
        expect(chain.item?.refresh == "r8", "stored later")

        // app killed before Drime saw the request: the next start just asks again
        drime.offline = true; wait(3700); _ = await thrown { try await k.valid() }; drime.offline = false
        k = app(); expect(try await k.valid() == "a9", "killed before the request")

        // app killed between Drime's answer and storing it (or the answer lost): reconnect, nothing else
        drime.loseAnswer = true; wait(3700)
        expect(await thrown { try await k.valid() } == .temporary(-1), "answer lost")
        expect(chain.item?.refresh == "r9", "old pair still there")
        k = app()
        let told = Told(); k.changed = { told.add() }
        expect(await thrown { try await k.valid() } == .ended, "Drime ends it")
        expect(k.state == .ended && k.account == 7 && told.count == 1, "reconnect, account known")
        expect(chain.item?.refresh == "" && chain.item?.ended == true, "dead tokens are blank")
        let before = drime.refreshes
        expect(await thrown { try await k.valid() } == .ended, "stays ended")
        expect(app().state == .ended && drime.refreshes == before, "not asked again, also after a restart")

        // signing in again
        expect(k.replace(drime.start2(clock.now)), "sign in again")
        expect(k.state == .usable("a11"), "connected again")

        // Drime refuses the app: paused, not signed out
        wait(3700); drime.next = (401, #"{"error":"invalid_client"}"#)
        expect(await thrown { try await k.valid() } == .client("invalid_client"), "client refused")
        expect(k.state == .ended && chain.item?.refresh == "r11", "shown as ended, tokens kept")
        expect(await thrown { try await k.valid() } == .client("paused"), "not asked all the time")
        wait(3700); expect(try await k.valid() == "a12", "works again later")

        // disconnected while a refresh is under way: the new pair is not kept, and ended at Drime
        wait(3700); drime.slow = true
        let late = Task { [k] in try await k.valid() }
        try await Task.sleep(nanoseconds: 20_000_000)
        expect(k.remove(disconnecting: true)?.refresh == "r12", "what to revoke")
        expect(await thrown { try await late.value } == OAuthFailure.none, "late refresh")
        expect(chain.item == nil && k.state == .none && drime.revoked == ["r13"], "fresh pair revoked")

        // signed in again while an old refresh is under way: the old one changes nothing and revokes nothing
        expect(k.replace(drime.start()), "connected"); let old = Task { [k] in try await k.valid() }
        try await Task.sleep(nanoseconds: 20_000_000)
        var mine = drime.start(); mine.expires = clock.now + 3600
        expect(k.replace(mine), "replaced"); _ = await thrown { try await old.value }
        expect(chain.item == mine && drime.revoked.count == 1, "new sign-in untouched")
        // the Keychain refuses a new sign-in: what was there still counts
        chain.full = true; expect(!k.replace(drime.start()) && k.state == .usable(mine.access), "not replaced")
    }

    #if canImport(Network)
    /// The real listener, called the way a browser does.
    static func listener() async throws {
        final class Box: @unchecked Sendable { let lock = NSLock(); var all: [OAuthCallback] = [] }
        final class Stay: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
            func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                            newRequest request: URLRequest) async -> URLRequest? { nil }
        }
        let box = Box()
        let loop = OAuthLoopback(state: "s") { c in box.lock.withLock { box.all.append(c) } }
        let port = try await loop.open()
        func get(_ t: String) async throws -> Int {
            var r = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(t)")!); r.timeoutInterval = 10
            return ((try await URLSession.shared.data(for: r, delegate: Stay())).1 as? HTTPURLResponse)?.statusCode ?? 0
        }
        let wrong = try await get("/oauth/callback?code=c&state=x")
        expect(wrong == 400, "listener: wrong state")
        loop.close(); expect(!loop.isOpen, "listener: closed")
        try await loop.reopen()
        let right = try await get("/oauth/callback?code=c&state=s")
        expect(right == 302, "listener: callback after reopening")
        let twice = try await get("/oauth/callback?code=d&state=s")
        expect(twice == 200 && box.lock.withLock { box.all } == [.code("c")], "listener: one result")
        loop.close()
        do { _ = try await get("/oauth/callback?code=c&state=s"); expect(false, "listener: gone") } catch {}
    }
    #endif
}

final class Told: @unchecked Sendable {
    private let lock = NSLock(); private var n = 0
    func add() { lock.withLock { n += 1 } }
    var count: Int { lock.withLock { n } }
}
extension FakeDrime {
    func start2(_ now: Date) -> OAuthTokens { var t = start(); t.expires = now + 3600; return t }
}
