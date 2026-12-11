import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
#if canImport(CloudRollCore)
@testable import CloudRollCore
#else
@testable import CloudRoll
#endif

final class DrimeContractTests: XCTestCase, @unchecked Sendable {
    func testDirectUploadAndIntegrityContract() async throws {
        let folder = CloudEntry(id: 12, name: "Originals", type: "folder", hash: "folder-hash", parentId: nil)
        let sequence = ScriptedTransport([
            .init("POST", "/api/v1/uploads", body: """
            {"fileEntry":{"id":42,"name":"resource-0.heic","type":"image","hash":"abc","parent_id":12}}
            """) { request in
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
                let payload = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
                XCTAssertTrue(payload.contains("name=\"parentId\"\r\n\r\n12"))
                XCTAssertTrue(payload.contains("filename=\"resource-0.heic\""))
            },
            .init("POST", "/api/v1/file-entries/42/verify-integrity",
                  body: """
                  {"verified":false,"serverHash":"another-value"}
                  """) { _ in }
        ])
        let provider = DrimeProvider(token: "test-token", transport: sequence)
        let work = try Staging.directory(in: FileManager.default.temporaryDirectory)
        defer { try? FileManager.default.removeItem(at: work) }
        let file = work.appendingPathComponent("photo")
        try Data([42]).write(to: file)
        let entry = try await provider.upload(file, name: "resource-0.heic", in: folder)
        do {
            try await provider.verify(entry, sha256: FileDigest.read(file).sha256)
            XCTFail("Mismatched bytes must fail even on HTTP 200")
        } catch {
            XCTAssertEqual(error as? RollError, .integrity)
        }
        let requests = await sequence.remaining()
        XCTAssertEqual(requests, 0)
    }

    func testMultipartUsesUnauthenticatedStoragePutAndRegistersEntry() async throws {
        let folder = CloudEntry(id: 7, name: "Originals", type: "folder", hash: "folder-hash", parentId: nil)
        let sequence = ScriptedTransport([
            .init("POST", "/api/v1/s3/multipart/create", body: """
            {"uploadId":"test-upload","key":"prefix/random.mov","acl":null}
            """) { _ in },
            .init("POST", "/api/v1/s3/multipart/batch-sign-part-urls", body: """
            {"urls":[{"partNumber":1,"url":"https://storage.invalid/part?signature=opaque"}]}
            """) { _ in },
            .init("PUT", "/part", body: "", headers: ["ETag": "\"test-etag\""]) { request in
                XCTAssertEqual(request.url?.host, "storage.invalid")
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                XCTAssertEqual(request.httpBody?.count, 5 * 1024 * 1024)
            },
            .init("POST", "/api/v1/s3/multipart/complete", body: """
            {"status":"success"}
            """) { request in
                let parts = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
                XCTAssertEqual((parts?["parts"] as? [[String: Any]])?.first?["ETag"] as? String, "\"test-etag\"")
            },
            .init("POST", "/api/v1/s3/entries", body: """
            {"fileEntry":{"id":9,"name":"resource-0.mov","type":"video","hash":"test-file","parent_id":7}}
            """) { request in
                let entry = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
                XCTAssertEqual(entry?["filename"] as? String, "random.mov")
                XCTAssertEqual(entry?["clientName"] as? String, "resource-0.mov")
            }
        ])
        let provider = DrimeProvider(token: "test-token", transport: sequence)
        let work = try Staging.directory(in: FileManager.default.temporaryDirectory)
        defer { try? FileManager.default.removeItem(at: work) }
        let file = work.appendingPathComponent("video")
        try Data(count: 5 * 1024 * 1024).write(to: file)
        let entry = try await provider.upload(file, name: "resource-0.mov", in: folder)
        XCTAssertEqual(entry.id, 9)
        let requests = await sequence.remaining()
        XCTAssertEqual(requests, 0)
    }

    func testMultipartAbortsWhenDrimeExplicitlyReturnsPublicACL() async throws {
        let folder = CloudEntry(id: 7, name: "Originals", type: "folder", hash: "folder-hash", parentId: nil)
        let sequence = ScriptedTransport([
            .init("POST", "/api/v1/s3/multipart/create", body: """
            {"uploadId":"test-upload","key":"prefix/random.bin","acl":"public-read"}
            """) { _ in },
            .init("POST", "/api/v1/s3/multipart/abort", body: """
            {"status":"success"}
            """) { _ in }
        ])
        let provider = DrimeProvider(token: "test-token", transport: sequence)
        let work = try Staging.directory(in: FileManager.default.temporaryDirectory)
        defer { try? FileManager.default.removeItem(at: work) }
        let file = work.appendingPathComponent("media")
        try Data(count: 5 * 1024 * 1024).write(to: file)
        do {
            _ = try await provider.upload(file, name: "private.bin", in: folder)
            XCTFail("An explicitly public upload must not proceed")
        } catch {
            XCTAssertEqual(error as? RollError, .invalidResponse)
        }
        let requests = await sequence.remaining()
        XCTAssertEqual(requests, 0)
    }

    func testRevokedTokenIsRejected() async throws {
        let sequence = ScriptedTransport([.init("GET", "/api/v1/users/me", body: "{}", status: 401) { _ in }])
        do {
            _ = try await DrimeProvider(token: "revoked", transport: sequence).account()
            XCTFail("Revoked token should have failed")
        } catch {
            XCTAssertEqual(error as? RollError, .http(401))
        }
    }

    func testLiveDrimeWithDisposableFolder() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let token = environment["CLOUDROLL_DRIME_TEST_TOKEN"], !token.isEmpty else {
            if environment["CLOUDROLL_REQUIRE_DRIME_TEST"] == "1" {
                XCTFail("The manually requested Drime test requires the test-only secret.")
                return
            }
            throw XCTSkip("Opt-in Drime test token is absent")
        }
        let provider = DrimeProvider(token: token, transport: SmokeTransport())
        var step = "check the test account"
        do {
            _ = try await provider.account()
            step = "create a disposable folder"
            let folder = try await provider.createFolder("CloudRollTest-" + UUID().uuidString, in: nil)
            let work = try Staging.directory(in: FileManager.default.temporaryDirectory)
            defer { try? FileManager.default.removeItem(at: work) }
            for (name, count) in [("small.bin", 1024), ("multipart.bin", 6 * 1024 * 1024)] {
                let original = work.appendingPathComponent(name)
                let received = work.appendingPathComponent("received-" + name)
                try Data(repeating: 0x7b, count: count).write(to: original)
                let digest = try FileDigest.read(original)
                step = "upload \(name)"
                let uploaded = try await provider.upload(original, name: name, in: folder)
                step = "verify \(name) in Drime"
                try await provider.verify(uploaded, sha256: digest.sha256)
                step = "download and verify \(name)"
                try await provider.download(uploaded, to: received)
                XCTAssertEqual(try FileDigest.read(received), digest)
            }
        } catch {
            // Transport errors can contain signed URLs. Keep public Actions diagnostics redacted.
            XCTFail("Could not \(step). \(RollError.message(error))")
        }
    }
}

/// Prints only known endpoint names, HTTP status and expected JSON field types.
private struct SmokeTransport: HTTPTransport {
    private let network = SessionTransport(cellular: false)

    func data(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (bytes, response) = try await network.data(request)
        switch request.url?.path {
        case "/api/v1/s3/multipart/create":
            report("multipart create", bytes, response, ["uploadId", "key", "acl", "status"])
        case "/api/v1/s3/multipart/batch-sign-part-urls":
            report("multipart sign", bytes, response, ["urls", "status"])
        case "/api/v1/s3/multipart/complete":
            report("multipart complete", bytes, response, ["location", "status"])
        case "/api/v1/s3/entries":
            report("multipart entry", bytes, response, ["fileEntry", "status"])
        default:
            if request.httpMethod == "PUT" {
                let etag = response.value(forHTTPHeaderField: "ETag")
                let representation = etag.map { $0.first == "\"" && $0.last == "\"" ? "quoted" : "unquoted" }
                print("Drime storage PUT HTTP \(response.statusCode); ETag \(representation ?? "missing").")
            }
        }
        return (bytes, response)
    }

    func download(_ request: URLRequest, to file: URL) async throws -> HTTPURLResponse {
        try await network.download(request, to: file)
    }

    private func report(_ endpoint: String, _ bytes: Data, _ response: HTTPURLResponse, _ fields: [String]) {
        let payload = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any]
        let shape = fields.map { field in
            let value = payload?[field]
            return "\(field)=\(value.map { String(describing: type(of: $0)) } ?? "missing")"
        }.joined(separator: ", ")
        print("Drime \(endpoint) HTTP \(response.statusCode); \(shape).")
        if endpoint == "multipart create", let acl = payload?["acl"] as? String {
            print("Drime multipart create declares private ACL: \(acl.lowercased() == "private").")
        }
        if endpoint == "multipart sign", let row = (payload?["urls"] as? [[String: Any]])?.first {
            print("Drime multipart sign includes a string URL: \(row["url"] is String); numeric part number: \(row["partNumber"] is NSNumber).")
        }
    }
}

private actor ScriptedTransport: HTTPTransport {
    struct Step: Sendable {
        let method: String
        let path: String
        let body: String
        let status: Int
        let headers: [String: String]
        let inspect: @Sendable (URLRequest) -> Void

        init(_ method: String, _ path: String, body: String, status: Int = 200,
             headers: [String: String] = [:], inspect: @escaping @Sendable (URLRequest) -> Void) {
            self.method = method
            self.path = path
            self.body = body
            self.status = status
            self.headers = headers
            self.inspect = inspect
        }
    }

    private var steps: [Step]
    init(_ steps: [Step]) { self.steps = steps }

    func data(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard !steps.isEmpty, let url = request.url else {
            XCTFail("Unexpected request")
            throw RollError.invalidResponse
        }
        let step = steps.removeFirst()
        XCTAssertEqual(request.httpMethod, step.method)
        XCTAssertEqual(url.path, step.path)
        step.inspect(request)
        let response = HTTPURLResponse(url: url, statusCode: step.status, httpVersion: nil, headerFields: step.headers)!
        return (Data(step.body.utf8), response)
    }

    func remaining() -> Int { steps.count }

    func download(_ request: URLRequest, to file: URL) async throws -> HTTPURLResponse {
        throw RollError.unsupported
    }
}
