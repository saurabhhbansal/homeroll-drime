import CryptoKit
import Foundation

/// "Sign in with Drime": Drime's page (`OAuthSheet`), then the tokens for its answer. One object per attempt.
@MainActor
final class DrimeSignIn {
    enum Failure: LocalizedError {
        case cancelled, declined, timeout, interrupted, workspaces, page(String)
        var errorDescription: String? {
            switch self {
            case .cancelled: nil
            case .declined:
                String(localized: "Drime did not connect this app. If you did not decline it yourself, the app has probably reached the number of people Drime allows before it has reviewed the app – connect with an access token instead.")
            case .timeout: String(localized: "The sign-in took too long. Please try again.")
            case .interrupted: String(localized: "The sign-in was interrupted. Please try again.")
            case .workspaces: String(localized: "Drime doesn’t let this app see your workspaces yet. Your backup goes on as before.")
            case .page(let e): String(localized: "Drime could not complete the sign-in (\(e)). Try again later or connect with an access token.")
            }
        }
    }

    /// The new tokens (nothing is stored yet), or why not.
    /// `workspaces`: also ask for the list of them. Without `must` the sign-in goes on when Drime refuses that.
    func run(workspaces: Bool = false, must: Bool = false) async throws -> OAuthTokens {
        if workspaces {
            for scopes in [DrimeOAuth.scopes, DrimeOAuth.scopes.filter { $0 != DrimeOAuth.storage }] {
                do { return try await run(scopes + [DrimeOAuth.workspaces]) } catch Failure.page("invalid_scope") {}
            }
            if must { throw Failure.workspaces }
        }
        do { return try await run(DrimeOAuth.scopes) }
        // not ticked for this application at Drime: the sign-in must work all the same, only without the storage
        catch Failure.page("invalid_scope") { return try await run(DrimeOAuth.scopes.filter { $0 != DrimeOAuth.storage }) }
    }

    private func run(_ scopes: [String]) async throws -> OAuthTokens {
        let client = DrimeOAuth.clientID
        let state = DrimeOAuth.random(), verifier = DrimeOAuth.random(48)
        let challenge = DrimeOAuth.challenge(verifier) { Data(SHA256.hash(data: $0)) }
        do {
            return try await OAuthSheet().run(state: state, page: { redirect in
                DrimeOAuth.authorize(client: client, redirect: redirect, state: state, challenge: challenge, scopes: scopes)
            }, exchange: { code, redirect in
                try await self.exchange(code, verifier: verifier, redirect: redirect, client: client)
            })
        } catch let e as OAuthSheet.Failure {
            switch e {
            // the user said no, or the app is at Drime's limit of 25 people: Drime uses one word for both
            case .refused(let error): throw error == "access_denied" ? Failure.declined : Failure.page(error)
            case .cancelled: throw Failure.cancelled
            case .timeout: throw Failure.timeout
            case .interrupted: throw Failure.interrupted
            }
        }
    }

    /// The code is good for a minute, once. Repeated only if the connection failed.
    private func exchange(_ code: String, verifier: String, redirect: String, client: String) async throws -> OAuthTokens {
        var tries = 0
        while true {
            do {
                let (status, d) = try await DrimeAPI.form(DrimeOAuth.tokenURL, [
                    ("grant_type", "authorization_code"), ("code", code), ("redirect_uri", redirect),
                    ("client_id", client), ("code_verifier", verifier)])
                return try OAuthReply.tokens(status, d, now: Date(), client: client)
            } catch let e as OAuthFailure {
                switch e {
                case .client(let why): throw Failure.page(why)
                default: throw Failure.interrupted
                }
            } catch is URLError where tries < 2 {
                tries += 1
                try await Task.sleep(for: .seconds(2))
            }
        }
    }
}
