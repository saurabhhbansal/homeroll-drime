import Foundation
#if RENDER
import CoreGraphics
import CoreImage
#endif

// Editing with an AI service: what is sent, what comes back.
//   swiftc App/Editor/EditState.swift App/Editor/CropMath.swift App/Editor/AIEdit.swift App/Editor/MagicBrush.swift scripts/check-ai.swift
// On a Mac add App/Editor/AIPatches.swift and -D RENDER: then the pictures that are sent and put together are checked too.

#if !canImport(Darwin)
extension String { init(localized s: String) { self = s } }
#endif

@main
enum CheckAI {
    nonisolated(unsafe) static var checks = 0
    static func check(_ ok: @autoclosure () -> Bool, _ what: @autoclosure () -> String, line: Int = #line) {
        checks += 1
        guard ok() else { print("FAILED line \(line): \(what())"); exit(1) }
    }

    static func main() throws {
        regions(); try calls(); answers(); try own(); words(); addresses(); models(); try marks(); steps(); brush()
        #if RENDER
        try Pictures.run()
        #endif
        print("Passed", checks, "AI editing checks")
    }

    static func inside(_ a: CGRect, _ b: CGRect) -> Bool { a.minX >= b.minX - 1 && a.minY >= b.minY - 1 && a.maxX <= b.maxX + 1 && a.maxY <= b.maxY + 1 }

    static func regions() {
        let photos = [CGSize(width: 4032, height: 3024), .init(width: 3024, height: 4032), .init(width: 8064, height: 6048), .init(width: 640, height: 480),
                      .init(width: 1290, height: 2796), .init(width: 12000, height: 2500), .init(width: 2000, height: 12000), .init(width: 1000, height: 1000), .init(width: 3, height: 2)]
        for p in photos { for s in AIService.allCases {
            let all = CGRect(origin: .zero, size: p)
            for x in stride(from: 0.0, through: 0.9, by: 0.15) { for y in stride(from: 0.0, through: 0.9, by: 0.15) { for w in [0.01, 0.1, 0.5, 1] { for h in [0.01, 0.3, 1] {
                let m = CGRect(x: x * p.width, y: y * p.height, width: w * p.width, height: h * p.height).intersection(all)
                let r = AIRegion.plan(photo: p, marked: m, for: s)
                check(inside(m, r.rect), "the marked part is sent \(p) \(m) \(r)")
                shape(r, s)
            } } } }
            let r = AIRegion.plan(photo: p, marked: nil, for: s)
            check(inside(all, r.rect), "the whole photo is sent \(p) \(r)")
            shape(r, s)
        } }
        // a small thing in a large photo: only its surroundings leave the iPhone, in full sharpness
        let r = AIRegion.plan(photo: photos[2], marked: CGRect(x: 4000, y: 3000, width: 200, height: 150), for: .google)
        check(r.rect.width == 1024 && r.rect.height == 1024 && r.width == 1024 && r.rect.contains(CGRect(x: 4000, y: 3000, width: 200, height: 150)), "small part \(r)")
        // 4:3 is sent as it is
        check(AIRegion.plan(photo: photos[0], marked: nil, for: .google).rect == CGRect(origin: .zero, size: photos[0]), "nothing added")
    }
    static func shape(_ r: AIRegion, _ s: AIService) {
        let is_ = Double(r.width) / Double(r.height), want = Double(r.rect.width / r.rect.height)
        if min(r.width, r.height) > 100 { check(abs(is_ / want - 1) < 0.03, "same shape \(r)") }
        if s == .custom {
            check(r.width % 16 == 0 && r.height % 16 == 0 && r.width * r.height <= 1_600_000 && r.width * r.height > 200_000, "not too much for a computer at home \(r)")
        } else if s == .openAI {
            check(r.width % 16 == 0 && r.height % 16 == 0 && max(r.width, r.height) <= 3840, "OpenAI's sizes \(r)")
            check((655_360...8_294_400).contains(r.width * r.height) && is_ <= 3.05 && is_ >= 1 / 3.05, "OpenAI's limits \(r)")
        } else {
            let v = r.ratio.split(separator: ":").compactMap { Double($0) }
            check(v.count == 2 && abs(v[0] / v[1] / want - 1) < 0.01, "Google's shape \(r)")
            if s == .openRouter { check(AIRegion.common.contains { $0.name == r.ratio }, "a shape every offered model knows \(r)") }
        }
    }

    static func calls() throws {
        let key = "not-a-real-key-0123456789", jpeg = Data([0xFF, 0xD8, 1, 2]), png = Data([0x89, 0x50, 3, 4])
        let region = AIRegion.plan(photo: CGSize(width: 4032, height: 3024), marked: CGRect(x: 10, y: 10, width: 50, height: 50), for: .google)
        let g = try AIEdit.call(.google, model: "gemini-nano-banana-2.1", quality: .fast, key: key, photo: jpeg, mask: png, prompt: "a \"b\"", region: region)
        check(g.url.absoluteString == "https://generativelanguage.googleapis.com/v1/models/gemini-nano-banana-2.1:generateContent", "Google's address")
        check(g.headers["x-goog-api-key"] == key && g.headers["Authorization"] == nil && !g.url.absoluteString.contains(key), "the key is in the header only")
        let o = try JSONSerialization.jsonObject(with: g.body!) as! [String: Any]
        let parts = ((o["contents"] as! [[String: Any]])[0]["parts"] as! [[String: Any]])
        check(parts.count == 3 && parts[0]["text"] as? String == "a \"b\"", "text, photo, mask")
        check((parts[1]["inline_data"] as! [String: String]) == ["mime_type": "image/jpeg", "data": jpeg.base64EncodedString()], "photo")
        check((parts[2]["inline_data"] as! [String: String])["mime_type"] == "image/png", "mask")
        let config = o["generationConfig"] as! [String: Any]
        check((config["imageConfig"] as! [String: String]) == ["aspectRatio": region.ratio, "imageSize": "1K"], "shape and size")
        check(!String(decoding: g.body!, as: UTF8.self).contains(key), "no key in the body")

        // the newest: a real mask, how long to think, its own address
        let n = try AIEdit.call(.google, model: AIService.google.models(.best)[0], quality: .best, key: key, photo: jpeg, mask: png, prompt: "p", region: region)
        check(n.url.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-nano-banana-3:generateContent", "the newest model's address")
        let no = try JSONSerialization.jsonObject(with: n.body!) as! [String: Any], np = (no["contents"] as! [[String: Any]])[0]["parts"] as! [[String: Any]]
        check(np.count == 3 && (np[0]["imageMetadata"] as! [String: String])["referenceType"] == "BASE_IMAGE" && (np[1]["imageMetadata"] as! [String: String])["referenceType"] == "MASK" && np[2]["text"] as? String == "p", "photo, mask, text")
        check((np[0]["inlineData"] as! [String: String])["mimeType"] == "image/jpeg" && (np[1]["inlineData"] as! [String: String])["mimeType"] == "image/png", "kinds of pictures")
        let nc = no["generationConfig"] as! [String: Any]
        check((nc["thinkingConfig"] as! [String: String]) == ["thinkingLevel": "MEDIUM"] && (nc["imageConfig"] as! [String: String]) == ["imageSize": "1K"], "with a mask no shape is asked for")
        let nw = try AIEdit.call(.google, model: "gemini-nano-banana-3", quality: .fast, key: key, photo: jpeg, mask: nil, prompt: "p", region: region)
        let wc = (try JSONSerialization.jsonObject(with: nw.body!) as! [String: Any])["generationConfig"] as! [String: Any]
        check((wc["thinkingConfig"] as! [String: String]) == ["thinkingLevel": "MINIMAL"] && (wc["imageConfig"] as! [String: String])["aspectRatio"] == region.ratio, "the whole photo keeps its shape")
        check(AIEdit.prompt(nil, marked: true, for: .google, model: "gemini-nano-banana-3").contains("the masked area") && AIEdit.surroundings(for: .google, model: "gemini-nano-banana-3").contains("the masked area"), "its words for the mask")
        for s in AIService.allCases { for q in AIQuality.allCases { check(s.models(q).isEmpty != s.graded && Set(s.models(q)).count == s.models(q).count, "models") } }

        let a = try AIEdit.call(.openAI, model: AIService.openAI.models(.best)[0], quality: .best, key: key, photo: png, mask: png, prompt: "x", region: region, boundary: "B")
        let text = String(decoding: a.body!, as: UTF8.self)
        check(a.url.absoluteString == "https://api.openai.com/v1/images/edits" && a.headers["Authorization"] == "Bearer " + key, "OpenAI's address")
        check(a.headers["Content-Type"] == "multipart/form-data; boundary=B" && text.hasPrefix("--B\r\n") && text.hasSuffix("\r\n--B--\r\n"), "form")
        check(text.contains("name=\"model\"\r\n\r\ngpt-image-2.6-sunburst\r\n") && text.contains("name=\"size\"\r\n\r\n1024x1024\r\n"), "fields")
        check(text.contains("name=\"quality\"\r\n\r\nhigh\r\n") && text.contains("name=\"complexity\"\r\n\r\nmedium\r\n"), "the price is not left to chance")
        check(text.contains("name=\"image[]\"; filename=\"photo.png\"") && text.contains("name=\"mask\"; filename=\"mask.png\"") && !text.contains(key), "files")
        let none = try AIEdit.call(.openAI, model: AIService.openAI.models(.fast)[0], quality: .fast, key: key, photo: png, mask: nil, prompt: "x", region: region)
        check(!String(decoding: none.body!, as: UTF8.self).contains("mask"), "no mask")
        for s in AIService.allCases where s.graded { for q in AIQuality.allCases {
            let t = AIEdit.test(s, quality: q, key: key)
            check(t.method == "GET" && t.body == nil && t.url.host == s.host && !t.url.absoluteString.contains(key), "key test")
        } }
        check(AIService.clean("  \(key)\n") == key && AIService.clean("short") == nil && AIService.clean("two words in a key 123") == nil && AIService.clean(key + "\r\nX: y") == nil, "pasted key")
        for s in AIService.allCases {
            check(AIEdit.prompt(nil, marked: true, for: s).contains("Remove") && AIEdit.prompt("  ", marked: true, for: s).contains("Remove"), "clean up")
            check(AIEdit.prompt(" a red door ", marked: true, for: s).contains("like this: a red door\n"), "change a part")
            check(AIEdit.prompt("more blue sky", marked: false, for: s).contains("more blue sky") && !AIEdit.prompt("x", marked: false, for: s).contains("mask"), "change the photo")
        }
    }

    /// OpenRouter, and a server of the owner's
    static func own() throws {
        let key = "not-a-real-key-0123456789", jpeg = Data([0xFF, 0xD8, 1, 2]), png = Data([0x89, 0x50, 3, 4])
        let region = AIRegion.plan(photo: CGSize(width: 4032, height: 3024), marked: CGRect(x: 10, y: 10, width: 50, height: 50), for: .openRouter)
        func routed(_ sizes: [String]?, mask: Data?) throws -> (AICall, [String: Any]) {
            let m = AIModel(id: "a/b", sizes: sizes)
            let c = try AIEdit.call(.openRouter, model: m.id, quality: .fast, key: key, photo: jpeg, mask: mask, prompt: "p", region: region, own: AIOwn(model: m))
            return (c, try JSONSerialization.jsonObject(with: c.body!) as! [String: Any])
        }
        let (c, o) = try routed(["1K", "2K"], mask: png)
        check(c.url.absoluteString == "https://openrouter.ai/api/v1/images" && c.headers["Authorization"] == "Bearer " + key, "OpenRouter's address")
        let refs = o["input_references"] as! [[String: Any]]
        check(refs.count == 2 && refs.allSatisfy { $0["type"] as? String == "image_url" }, "photo and marks")
        check((refs[0]["image_url"] as! [String: String])["url"] == "data:image/jpeg;base64," + jpeg.base64EncodedString() && (refs[1]["image_url"] as! [String: String])["url"] == "data:image/png;base64," + png.base64EncodedString(), "the photo first")
        check(o["model"] as? String == "a/b" && o["prompt"] as? String == "p" && o["aspect_ratio"] as? String == region.ratio && o["resolution"] as? String == "1K", "shape and size")
        check(!String(decoding: c.body!, as: UTF8.self).contains(key), "no key in the body")
        let (_, two) = try routed(["2K", "4K"], mask: nil)
        check(o["quality"] == nil, "no quality where none is known")
        let fine = AIModel(id: "a/b", qualities: ["low", "medium"])
        let priced = String(decoding: try AIEdit.call(.openRouter, model: "a/b", quality: .fast, key: key, photo: jpeg, mask: nil, prompt: "p", region: region, own: AIOwn(model: fine)).body!, as: UTF8.self)
        check(priced.contains("\"quality\":\"medium\""), "nor there")
        check(two["resolution"] as? String == "2K" && (two["input_references"] as! [Any]).count == 1, "only a size it knows")
        let unknown = try routed(nil, mask: nil).1, small = try routed(["512"], mask: nil).1
        check(unknown["resolution"] == nil && small["resolution"] == nil, "no size where none is known")
        check(AIEdit.prompt(nil, marked: true, for: .openRouter, model: "google/gemini-nano-banana-3").contains("white in the second image") && AIEdit.surroundings(for: .openRouter).contains("white in the second image"), "the marks are explained")
        check(AIEdit.test(.openRouter, quality: .fast, key: key).url.absoluteString == "https://openrouter.ai/api/v1/key" && AIEdit.openRouterModels.headers.isEmpty, "the list needs no key")

        let base = AIAddress.parse("192.168.1.10:8080")!, mine = AIOwn(model: AIModel(id: "m"), base: base)
        func call(_ plain: Bool, key: String, mask: Data? = png) throws -> (AICall, String) {
            let c = try AIEdit.call(.custom, model: "m", quality: .fast, key: key, photo: png, mask: mask, prompt: "x", region: region, own: mine, plain: plain, boundary: "B")
            return (c, String(decoding: c.body!, as: UTF8.self))
        }
        let (full, text) = try call(false, key: key)
        check(full.url.absoluteString == "http://192.168.1.10:8080/v1/images/edits" && full.headers["Authorization"] == "Bearer " + key, "the owner's address")
        check(text.contains("name=\"mask\"; filename") && text.contains("name=\"mask_image\"; filename") && text.contains("name=\"response_format\"\r\n\r\nb64_json\r\n") && !text.contains("complexity") && !text.contains(key), "all names of the mask")
        let (_, less) = try call(true, key: key)
        check(less.contains("name=\"mask\"; filename") && !less.contains("mask_image") && !less.contains("response_format"), "only what OpenAI knows")
        let keyless = try call(false, key: ""), bare = try call(false, key: "", mask: nil)
        check(keyless.0.headers["Authorization"] == nil, "no key, no header")
        check(!bare.1.contains("mask"), "no mask")
        do { _ = try AIEdit.call(.custom, model: "m", quality: .fast, key: "", photo: png, mask: nil, prompt: "x", region: region); check(false, "no address") } catch {}
        check(AIEdit.test(.custom, quality: .fast, key: "", base: base).url.absoluteString == "http://192.168.1.10:8080/v1/models", "asks for its models")
        // the key goes nowhere else
        check(AIEdit.mayGo(.custom, full.url, base: base) && !AIEdit.mayGo(.custom, full.url, base: nil) && !AIEdit.mayGo(.custom, URL(string: "http://192.168.1.11:8080/v1/images/edits")!, base: base)
              && !AIEdit.mayGo(.custom, URL(string: "http://192.168.1.10:81/v1")!, base: base) && !AIEdit.mayGo(.custom, URL(string: "http://example.com/v1")!, base: URL(string: "http://example.com/v1")!), "only the saved server")
        check(AIEdit.mayGo(.openRouter, c.url, base: nil) && !AIEdit.mayGo(.openAI, c.url, base: nil) && !AIEdit.mayGo(.openRouter, URL(string: "http://openrouter.ai/x")!, base: nil), "each service its own host")

        func said(_ status: Int, _ json: String) -> AIFailure { AIEdit.failure(.custom, status: status, Data(json.utf8))! }
        check(said(500, #"{"error":"out of memory"}"#).text.contains("out of memory") && said(422, #"{"detail":"Field 'image' is required"}"#).text.contains("Field"), "the server's own words")
        check(said(401, "").kind == .key && said(404, "").kind == .refused && said(503, "").kind == .busy, "kinds")
        check(AIEdit.triesPlain(.custom, status: 400, kind: said(400, "{}").kind) && !AIEdit.triesPlain(.openAI, status: 400, kind: .other) && !AIEdit.triesPlain(.custom, status: 500, kind: .other), "asked once more, plainly")
        let sq = AIRegion(rect: .zero, width: 1536, height: 1024, ratio: "3:2")
        check(AIEdit.fits(width: 1264, height: 848, sq) && AIEdit.fits(width: 768, height: 512, sq) && !AIEdit.fits(width: 1024, height: 1024, sq) && !AIEdit.fits(width: 0, height: 0, sq), "the same shape in any size")
    }

    /// The owner's own instructions take the place of the app's, never of what the app itself has to say.
    static func words() {
        typealias W = AIWords
        var w = W()
        for s in AIService.allCases {
            w.own = [:]
            let area = s.maskIsPicture ? "white in the second image" : s == .openAI ? "transparent area" : "masked area"
            check(AIEdit.prompt(nil, marked: true, for: s).contains(W.standard(.remove)) && AIEdit.surroundings(for: s).contains(W.standard(.extend)), "the app's words")
            w.own = [.remove: "MINE-R", .change: "MINE-C", .extend: "MINE-E"]
            let a = AIEdit.prompt("", marked: true, for: s, words: w), b = AIEdit.prompt("hat", marked: true, for: s, words: w), c = AIEdit.prompt("hat", marked: false, for: s, words: w), d = AIEdit.surroundings(for: s, words: w)
            check(a.contains("MINE-R") && !a.contains(W.standard(.remove)) && b.contains("MINE-C") && b.contains("hat") && c.contains("MINE-C") && c.contains("hat") && d.contains("MINE-E"), "each in its place")
            check([a, b, d].allSatisfy { $0.contains(area) && $0.contains("framing and size") } && c.contains("framing and size"), "marks and place are always told")
        }
        check(W.clean("  ", .remove) == nil && W.clean(W.standard(.change) + "\n", .change) == nil && W.clean(" x ", .extend) == "x" && W.clean(String(repeating: "a", count: 9000), .remove)!.count == W.limit, "what is kept")
    }

    static func addresses() {
        func at(_ s: String) -> String? { AIAddress.parse(s)?.absoluteString }
        check(at("192.168.1.10:8080") == "http://192.168.1.10:8080/v1" && at(" https://api.deepinfra.com/v1/ ") == "https://api.deepinfra.com/v1", "as typed")
        check(at("api.example.com") == "https://api.example.com/v1" && at("mac.local:1234/v1/images/edits") == "http://mac.local:1234/v1" && at("nas:8080") == "http://nas:8080/v1", "what is missing is added")
        check(at("https://example.com/openai/v1/models") == "https://example.com/openai/v1" && at("HTTP://10.0.0.2") == "http://10.0.0.2/v1", "paths")
        for bad in ["", "  ", "http://example.com/v1", "http://8.8.8.8", "http://134744072", "http://0x08080808", "http://192.168.1.10.example.com", "http://192.168.1.999", "http://010.8.8.8", "ftp://nas", "https://me:pw@example.com",
                    "https://example.com/v1?key=1", "https://example.com/#a", "http://", "two words", "http://172.32.0.1", "http://100.128.0.1", "http://.local"] {
            check(at(bad) == nil, "not allowed: \(bad)")
        }
        for ok in ["http://172.16.0.1", "http://100.100.1.1", "http://[fd00::1]:80", "http://localhost:4000", "http://127.0.0.1"] { check(at(ok) != nil, "own network: \(ok)") }
    }

    static func models() {
        let all = AIRegion.common.map { "\"\($0.name)\"" }.joined(separator: ",")
        func one(_ id: String, refs: Int, shapes: String, more: String = "") -> String {
            #"{"id":"\#(id)","name":"Maker: Name","supported_parameters":{"input_references":{"type":"range","min":0,"max":\#(refs)},"aspect_ratio":{"type":"enum","values":[\#(shapes)]}\#(more)}}"#
        }
        let list = "{\"data\":[" + [one("a/good", refs: 5, shapes: all, more: #","resolution":{"type":"enum","values":["1K","2K"]}"#), one("a/one-picture", refs: 1, shapes: all), one("a/few-shapes", refs: 5, shapes: "\"1:1\""),
                                     one("a/v4-styles", refs: 5, shapes: all), one("a/drawing", refs: 5, shapes: all, more: #","output_format":{"type":"enum","values":["svg"]}"#), #"{"id":"a/nothing"}"#].joined(separator: ",") + "]}"
        let found = AIModel.openRouter(Data(list.utf8))
        check(found.map(\.id) == ["a/good"] && found[0].sizes == ["1K", "2K"] && found[0].title == "Name", "only models that can do it \(found)")
        check(AIModel.plain(Data(#"{"data":[{"id":"x"},{"id":"x"},{"id":""},{"no":1},{"id":"y"}]}"#.utf8)).map(\.id) == ["x", "y"], "a server's list")
        check(AIModel.plain(Data("nonsense".utf8)).isEmpty && AIModel.openRouter(Data()).isEmpty, "no list")
        check(try! JSONDecoder().decode(AIModel.self, from: Data(#"{"id":"x"}"#.utf8)) == AIModel(id: "x"), "older settings")
        if let f = ProcessInfo.processInfo.environment["OPENROUTER_LIST"], let d = FileManager.default.contents(atPath: f) {
            let now = AIModel.openRouter(d)
            print("OpenRouter offers", now.count, "that fit"); now.forEach { print("  ", $0.id, $0.sizes ?? []) }
            check(now.contains { $0.id == AIModel.suggested.id }, "the suggested one is there")
        }
    }

    static func answers() {
        func kind(_ s: AIService, _ status: Int, _ json: String) -> (AIFailure.Kind?, Data?, String) {
            do { return (nil, try AIEdit.picture(s, status: status, Data(json.utf8)), "") } catch { let f = error as! AIFailure; return (f.kind, nil, f.text) }
        }
        let pic = Data("picture".utf8), b = pic.base64EncodedString()
        check(kind(.google, 200, #"{"candidates":[{"content":{"parts":[{"thought":true,"inlineData":{"mimeType":"image/png","data":"AAAA"}},{"text":"ok"},{"inlineData":{"mimeType":"image/png","data":"\#(b)"}}]},"finishReason":"STOP"}]}"#).1 == pic, "Google's picture")
        check(kind(.google, 200, #"{"candidates":[{"content":{"parts":[{"thought":true,"inlineData":{"data":"AAAA"}}]},"finishReason":"STOP"}]}"#).0 == .other, "a draft is not the picture")
        check(kind(.google, 200, #"{"promptFeedback":{"blockReason":"PROHIBITED_CONTENT"}}"#).0 == .declined, "blocked question")
        check(kind(.google, 200, #"{"candidates":[{"finishReason":"IMAGE_SAFETY"}]}"#).0 == .declined, "blocked answer")
        check(kind(.google, 200, #"{"candidates":[{"content":{"parts":[{"text":"no"}]},"finishReason":"STOP"}]}"#).0 == .other, "only text")
        check(kind(.google, 200, "nonsense").0 == .other, "nonsense")
        check(kind(.google, 400, #"{"error":{"code":400,"message":"API key not valid. Please pass a valid API key.","status":"INVALID_ARGUMENT","details":[{"reason":"API_KEY_INVALID"}]}}"#).0 == .key, "wrong key")
        check(kind(.google, 429, #"{"error":{"code":429,"message":"Quota exceeded","status":"RESOURCE_EXHAUSTED"}}"#).0 == .limit, "limit")
        check(kind(.openAI, 200, #"{"created":0,"data":[{"b64_json":"\#(b)"}]}"#).1 == pic, "OpenAI's picture")
        let bad = kind(.openAI, 401, #"{"error":{"message":"Incorrect API key provided: sk-abc***xyz.","type":"invalid_request_error","code":"invalid_api_key"}}"#)
        check(bad.0 == .key && !bad.2.contains("sk-"), "wrong key")
        check(kind(.openAI, 429, #"{"error":{"message":"You exceeded your current quota","type":"insufficient_quota","code":"insufficient_quota"}}"#).0 == .limit, "no credit")
        check(kind(.openAI, 400, #"{"error":{"message":"rejected","type":"image_generation_user_error","code":"moderation_blocked"}}"#).0 == .declined, "declined")
        let org = kind(.openAI, 403, #"{"error":{"message":"Your organization must be verified. Go to https://platform.openai.com/settings/organization/general and key sk-verysecret","code":null}}"#)
        check(org.0 == .refused && org.2.contains("must be verified") && org.2.contains("https://platform") && !org.2.contains("secret"), "not allowed \(org.2)")
        check(kind(.openAI, 503, "").0 == .busy, "busy")
        check(kind(.openRouter, 200, #"{"data":[{"b64_json":"\#(b)","media_type":"image/png"}]}"#).1 == pic && kind(.custom, 200, #"{"data":[{"b64_json":"\#(b)"}]}"#).1 == pic, "the others' pictures")
        check(kind(.openRouter, 401, #"{"error":{"message":"No cookie auth credentials found","code":401}}"#).0 == .key && kind(.openRouter, 402, #"{"error":{"message":"x","code":402}}"#).0 == .limit, "OpenRouter's words")
        check(kind(.custom, 200, #"{"data":[{"url":"http://x/y.png"}]}"#).0 == .other, "a link is no picture")
        check(!AIEdit.harmless("x " + String(repeating: "a", count: 60)).contains("aaa") && AIEdit.harmless(String(repeating: "word ", count: 100)).count <= 201, "short and harmless")
    }

    static func steps() {
        typealias E = AIEdit
        func again(_ s: E.Step) -> Bool { if case .again(let t) = s { t > 0 && t < 10 } else { false } }
        check(again(E.step(status: 503, kind: .busy, tried: 1, more: true)) && E.step(status: 503, kind: .busy, tried: 2, more: true) == .other, "overloaded: once more, then the next model")
        check(again(E.step(status: 503, kind: .busy, tried: 2, more: false)) && E.step(status: 503, kind: .busy, tried: 3, more: false) == .stop, "the last model gets three")
        check(E.step(status: 404, kind: .other, tried: 1, more: true) == .other && E.step(status: 404, kind: .other, tried: 1, more: false) == .stop, "a model that is gone")
        check(E.step(status: 429, kind: .limit, tried: 1, more: true) == .other, "used up for this model")
        check(E.step(status: 400, kind: .key, tried: 1, more: true) == .stop && E.step(status: 401, kind: .key, tried: 1, more: true) == .stop && E.step(status: 200, kind: .declined, tried: 1, more: true) == .stop, "nobody else is asked with a wrong key or after a no")
    }

    static func brush() {
        typealias B = MagicBrush
        let w = 100
        func plane(_ r: CGRect) -> [UInt8] { (0..<w * w).map { r.contains(CGPoint(x: $0 % w, y: $0 / w)) ? 255 : 0 } }
        let man = plane(CGRect(x: 40, y: 20, width: 15, height: 60))
        check(B.fit(stroke: plane(CGRect(x: 43, y: 30, width: 8, height: 30)), thing: man, circled: false) != nil, "brushed inside")
        check(B.fit(stroke: plane(CGRect(x: 36, y: 40, width: 20, height: 8)), thing: man, circled: false) != nil, "roughly across, over the edge")
        check(B.fit(stroke: plane(CGRect(x: 53, y: 20, width: 20, height: 60)), thing: man, circled: false) == nil, "mostly beside")
        check(B.fit(stroke: plane(CGRect(x: 45, y: 40, width: 4, height: 4)), thing: man, circled: false) == nil, "a spot on something large stays a spot")
        check(B.fit(stroke: plane(CGRect(x: 35, y: 15, width: 25, height: 70)), thing: man, circled: true) != nil, "circled")
        check(B.fit(stroke: plane(CGRect(x: 35, y: 15, width: 25, height: 20)), thing: man, circled: true) == nil, "only the head circled")
        check(B.fit(stroke: man, thing: plane(CGRect(x: 0, y: 0, width: 100, height: 90)), circled: false) == nil, "never the whole photo")
        check(B.fit(stroke: [], thing: [], circled: false) == nil && B.fit(stroke: plane(.zero), thing: man, circled: false) == nil, "nothing brushed")
        check(B.along((0..<50).map { CGPoint(x: $0, y: 0) }, count: 6).count == 6 && B.along([CGPoint(x: 1, y: 1)], count: 6).count == 1 && B.along([], count: 6).isEmpty, "points on the line")

        // who is in the way
        let star = CGRect(x: 0.35, y: 0.2, width: 0.3, height: 0.75)
        let far = CGRect(x: 0.1, y: 0.3, width: 0.05, height: 0.2), friend = CGRect(x: 0.7, y: 0.25, width: 0.25, height: 0.7), child = CGRect(x: 0.7, y: 0.55, width: 0.15, height: 0.4)
        check(B.distractions(people: [star, far, friend, child], things: []).people == [1], "only who is far behind")
        check(B.distractions(people: [star], things: []).people.isEmpty && B.distractions(people: [], things: []).people.isEmpty, "alone")
        check(B.distractions(people: [far, CGRect(x: 0.3, y: 0.3, width: 0.05, height: 0.2)], things: [(CGRect(x: 0.4, y: 0.2, width: 0.4, height: 0.6), 0.2)]).people.count == 2, "people around a building")
        let can = CGRect(x: 0.05, y: 0.9, width: 0.04, height: 0.05), bag = CGRect(x: 0.4, y: 0.5, width: 0.06, height: 0.06)
        check(B.distractions(people: [star], things: [(star, 0.15), (can, 0.0015), (bag, 0.003)]).things == [1], "a can on the ground, not the bag in the hand")

        let photo = CGSize(width: 4000, height: 3000)
        func dot(_ x: Double, _ y: Double) -> CleanStroke { CleanStroke(points: [CGPoint(x: x, y: y)], width: 0.02) }
        check(CleanStroke.groups([dot(0.1, 0.1), dot(0.9, 0.9), dot(0.105, 0.11)], in: photo).map(\.count) == [1, 2], "each place on its own")
        check(CleanStroke.groups([dot(0.1, 0.1), dot(0.14, 0.1), dot(0.12, 0.1)], in: photo).count == 1, "one joins two")
        let part = CGRect(x: 0.25, y: 0.5, width: 0.5, height: 0.25), s = dot(0.3, 0.6)
        let back = s.into(part).out(of: part)
        check(abs(back.points[0].x - 0.3) < 1e-9 && abs(back.points[0].y - 0.6) < 1e-9 && abs(back.width - 0.02) < 1e-9 && s.into(part).width == 0.04, "into a part and back")
        for m in [CGRect(x: 0, y: 0, width: 50, height: 50), CGRect(x: 3900, y: 2900, width: 100, height: 100), CGRect(x: 1000, y: 100, width: 900, height: 2800), CGRect(x: 0, y: 0, width: 4000, height: 3000)] {
            let r = AIRegion.here(photo: photo, marked: m)
            check(inside(m, r.rect) && inside(r.rect, CGRect(origin: .zero, size: photo)) && r.width == 512, "region for the iPhone's model \(r)")
        }
        check(AIRegion.here(photo: photo, marked: CGRect(x: 2000, y: 1000, width: 100, height: 60)).rect.size == CGSize(width: 512, height: 512), "small marks keep every pixel")
    }

    static func marks() throws {
        let circle = (0...40).map { i -> CGPoint in let a = Double(i) / 40 * 6; return CGPoint(x: 100 + 50 * cos(a), y: 100 + 50 * sin(a)) }
        check(CleanStroke.closes(circle, width: 20), "circle")
        check(!CleanStroke.closes((0...40).map { CGPoint(x: $0 * 4, y: 10) }, width: 20), "line")
        check(!CleanStroke.closes([CGPoint(x: 1, y: 1)], width: 20), "tap")
        check(!CleanStroke.closes((0...40).map { CGPoint(x: Double($0 % 20), y: Double($0) * 0.2) }, width: 20), "scribble on the spot")
        let photo = CGSize(width: 1000, height: 500)
        check(CleanStroke.box([CleanStroke(points: [CGPoint(x: 0.5, y: 0.5)], width: 0.1)], in: photo) == CGRect(x: 450, y: 200, width: 100, height: 100), "box")
        check(CleanStroke.box([CleanStroke(points: [CGPoint(x: 3, y: 3)], width: 0.1)], in: photo) == nil && CleanStroke.box([], in: photo) == nil, "nothing on the photo")

        // shown → photo → shown, for every crop and turn
        let size = CGSize(width: 4000, height: 3000)
        for angle in [0, 90, 180, 270] { for flip in [false, true] { for tilt in [0.0, 12] {
            var s = EditState(); s.angle = angle; s.mirrored = flip; s.straighten = tilt; s.crop = CGRect(x: 0.2, y: 0.1, width: 0.5, height: 0.4)
            let m = s.shown(size), p = CGPoint(x: 0.3, y: 0.8), q = m.fromPhoto(m.toPhoto(p))
            check(abs(q.x - p.x) < 1e-9 && abs(q.y - p.y) < 1e-9 && m.scale > 0, "there and back")
        } } }
        var s = EditState()
        check(s.shown(size).toPhoto(CGPoint(x: 0.25, y: 0.75)) == CGPoint(x: 0.25, y: 0.75) && s.shown(size).scale == 1, "uncropped")
        s.angle = 90
        let c = s.shown(size).toPhoto(CGPoint(x: 0, y: 0))
        check(abs(c.x) < 1e-9 && abs(c.y - 1) < 1e-9, "turned to the right: the lower left corner is now on top \(c)")

        s = EditState(); check(s.isIdentity && !s.hasPatches, "untouched")
        s.patches = []; check(s.isIdentity, "none left")
        s.patches = [AIPatch(id: "a", area: CGRect(x: 0, y: 0.1, width: 0.5, height: 0.5), strokes: [CleanStroke(points: [CGPoint(x: 0.1, y: 0.2)], width: 0.05, filled: true)])]
        check(!s.isIdentity && s.geometryOnly.patches == s.patches && s.lookOnly.patches == s.patches, "part of the photo")
        let again = try JSONDecoder().decode(EditState.self, from: JSONEncoder().encode(s))
        check(again == s, "round trip")
        let old = try JSONDecoder().decode(EditState.self, from: Data(#"{"cleanup":[{"points":[[0.1,0.2]],"width":0.1}]}"#.utf8))
        check(old.patches == nil && old.cleanup.first?.filled == nil, "older settings")
    }
}

#if RENDER
/// In real pixels: is the right part sent, is the mask in the right place, and does only the marked part change?
enum Pictures {
    static let c = CIContext(), sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    static func check(_ ok: Bool, _ what: String, line: Int = #line) { CheckAI.check(ok, what, line: line) }
    static func fill(_ r: Double, _ g: Double, _ b: Double, _ rect: CGRect) -> CIImage {
        CIImage(color: CIColor(red: r, green: g, blue: b, colorSpace: sRGB)!).cropped(to: rect)
    }
    /// Colour with see-through, x and y from the top left in 0…1
    static func at(_ img: CIImage, _ x: Double, _ y: Double) -> (r: Double, g: Double, b: Double, a: Double) {
        let e = img.extent
        var px = [UInt8](repeating: 0, count: 4)
        c.render(img, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: (e.minX + e.width * x).rounded(.down), y: (e.minY + e.height * (1 - y)).rounded(.down), width: 1, height: 1), format: .RGBA8, colorSpace: sRGB)
        return (Double(px[0]) / 255, Double(px[1]) / 255, Double(px[2]) / 255, Double(px[3]) / 255)
    }
    static func like(_ p: (r: Double, g: Double, b: Double, a: Double), _ r: Double, _ g: Double, _ b: Double, _ e: Double = 0.04) -> Bool {
        abs(p.r - r) < e && abs(p.g - g) < e && abs(p.b - b) < e
    }

    static func run() throws {
        AIPatchStore.folder = FileManager.default.temporaryDirectory.appending(path: "check-ai-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: AIPatchStore.folder) }
        // grey photo, blue on the right, a red thing at 0.3/0.25
        let e = CGRect(x: 0, y: 0, width: 4000, height: 3000)
        let photo = fill(0.8, 0.1, 0.1, CGRect(x: 1100, y: 2150, width: 200, height: 200))
            .composited(over: fill(0.2, 0.3, 0.7, CGRect(x: 2400, y: 0, width: 1600, height: 3000))).composited(over: fill(0.5, 0.5, 0.5, e))
        let mark = CleanStroke(points: [CGPoint(x: 0.27, y: 0.25), CGPoint(x: 0.33, y: 0.25)], width: 0.08)
        for service in AIService.allCases {
            let job = try AIPicture.job(photo, strokes: [mark], text: nil, service: service, quality: .fast, key: "not-a-real-key-0123456789", own: mine(service), context: c)
            let files = sent(try job.call(job.models.last!), service)
            check(files.count == 2, "photo and mask")
            let p = CIImage(data: files[0])!, m = CIImage(data: files[1])!
            check(p.extent.size == CGSize(width: job.region.width, height: job.region.height) && m.extent == p.extent, "same size \(p.extent) \(m.extent)")
            func inPart(_ x: Double, _ y: Double) -> (Double, Double) {
                let r = job.region.rect
                return ((x * 4000 - r.minX) / r.width, (y * 3000 - r.minY) / r.height)
            }
            let (x, y) = inPart(0.3, 0.25)
            check(like(at(p, x, y), 0.8, 0.1, 0.1) && like(at(p, x, 0.02), 0.5, 0.5, 0.5), "the marked part is in the middle of what is sent")
            let mid = at(m, x, y), out = at(m, 0.02, 0.02)
            check(service.maskIsPicture ? mid.r > 0.95 && out.r < 0.05 : mid.a < 0.05 && out.a > 0.95, "mask \(service) \(mid) \(out)")
            if service == .custom { both(files[1], free: (x, y), kept: (0.02, 0.02)) }

            // the service gives back a green thing, everything a little darker, and one wrong corner
            let k = 0.93, full = p.extent
            let answer = fill(0.1, 0.7, 0.2, CGRect(x: full.width * x - 60, y: full.height * (1 - y) - 60, width: 120, height: 120))
                .composited(over: fill(1, 1, 0, CGRect(x: 0, y: 0, width: 30, height: 30)))
                .composited(over: fill(0.5 * k, 0.5 * k, 0.5 * k, full))
            let patch = try AIPicture.patch(c.pngRepresentation(of: answer, format: .RGBA8, colorSpace: sRGB)!, job, context: c)
            check(AIPatchStore.has([patch]), "kept as a file")
            let done = AIPicture.laid([patch], on: photo)
            check(done.extent == e, "size stays")
            check(like(at(done, 0.3, 0.25), 0.1, 0.7, 0.2, 0.08), "the new thing is there \(at(done, 0.3, 0.25))")
            check(like(at(done, 0.262, 0.25), 0.5, 0.5, 0.5, 0.025), "same light in the marked part \(at(done, 0.262, 0.25))")
            check(like(at(done, 0.55, 0.9), 0.5, 0.5, 0.5, 0.01) && like(at(done, 0.8, 0.5), 0.2, 0.3, 0.7, 0.01), "the rest is untouched")
            let r = job.region.rect
            check(like(at(done, (r.minX + 8) / 4000, (r.maxY - 8) / 3000), 0.5, 0.5, 0.5, 0.01), "nothing outside the marks is taken over")
            // the same on the smaller preview
            let small = AIPicture.laid([patch], on: photo.transformed(by: CGAffineTransform(scaleX: 0.25, y: 0.25)))
            check(small.extent == CGRect(x: 0, y: 0, width: 1000, height: 750) && like(at(small, 0.3, 0.25), 0.1, 0.7, 0.2, 0.08) && like(at(small, 0.4, 0.4), 0.5, 0.5, 0.5, 0.02), "preview")

            // the whole photo
            let all = try AIPicture.job(photo, strokes: [], text: "warmer", service: service, quality: .fast, key: "not-a-real-key-0123456789", own: mine(service), context: c)
            check(sent(try all.call(all.models.last!), service).count == 1, "no mask")
            let whole = try AIPicture.patch(c.pngRepresentation(of: fill(0.9, 0.6, 0.2, CGRect(x: 0, y: 0, width: 1200, height: 900)), format: .RGBA8, colorSpace: sRGB)!, all, context: c)
            let new = AIPicture.laid([patch, whole], on: photo)
            check(new.extent == e && like(at(new, 0.01, 0.01), 0.9, 0.6, 0.2) && like(at(new, 0.99, 0.99), 0.9, 0.6, 0.2) && at(new, 0.999, 0.5).a > 0.99, "all of it")
            AIPatchStore.delete([patch.id, whole.id])
            check(!AIPatchStore.has([patch]) && AIPatchStore.has(nil) && AIPatchStore.has([]), "thrown away")
        }
        // on the iPhone: exactly the picture and the mask the model wants, and the photo's own light
        let (job, image, mask) = try AIPicture.here(photo, strokes: [mark], all: [mark], context: c)
        check(image.width == 512 && image.height == 512 && mask.width == 512 && mask.height == 512, "512 for the model")
        let hm = CIImage(cgImage: mask)
        check(at(hm, 0.5, 0.5).r > 0.95 && at(hm, 0.02, 0.02).r < 0.05, "marked in the middle")
        let filled = try AIPicture.patch(fill(0.5, 0.5, 0.5, CGRect(x: 0, y: 0, width: 512, height: 512)), job, context: c)
        let gone = AIPicture.laid([filled], on: photo)
        check(gone.extent == e && like(at(gone, 0.3, 0.25), 0.5, 0.5, 0.5, 0.02) && like(at(gone, 0.8, 0.5), 0.2, 0.3, 0.7, 0.01), "removed, the rest untouched")
        AIPatchStore.delete([filled.id])
        // What the model made up is a little too light and too red: carried over from the rim, where both show the same. Its colours are the
        // photo's, wide ones too.
        func numbers(_ r: Double, _ g: Double, _ b: Double) -> CIImage { fill(r, g, b, CGRect(x: 0, y: 0, width: 512, height: 512)) }
        let off = try AIPicture.patch(numbers(0.55, 0.53, 0.49), job, context: c), matched = AIPicture.laid([off], on: photo)
        check(like(at(matched, 0.3, 0.25), 0.5, 0.5, 0.5, 0.012) && like(at(matched, 0.265, 0.25), 0.5, 0.5, 0.5, 0.012), "the photo's own light \(at(matched, 0.3, 0.25))")
        check(off.grain == nil && off.canvas == nil, "no grain where the photo has none")
        let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
        let vivid = CIImage(color: CIColor(red: 0.95, green: 0.1, blue: 0.1, colorSpace: p3)!).cropped(to: e)
        let (vjob, vimage, _) = try AIPicture.here(vivid, strokes: [mark], all: [mark], context: c)
        let vpatch = try AIPicture.patch(CIImage(cgImage: vimage), vjob, context: c), vdone = AIPicture.laid([vpatch], on: vivid)
        var vp = [UInt8](repeating: 0, count: 4)
        c.render(vdone, toBitmap: &vp, rowBytes: 4, bounds: CGRect(x: 1200, y: 2250, width: 1, height: 1), format: .RGBA8, colorSpace: p3)
        check(abs(Int(vp[0]) - 242) < 6 && abs(Int(vp[1]) - 26) < 8, "a red beyond sRGB stays \(vp)")
        AIPatchStore.delete([off.id, vpatch.id])
        // a photo with grain: the smooth filled part gets the same
        let speck = CIFilter(name: "CIRandomGenerator")!.outputImage!.cropped(to: e).settingAlphaOne(in: e).applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0.02, y: 0.02, z: 0, w: 0), "inputGVector": CIVector(x: 0.02, y: 0.02, z: 0, w: 0), "inputBVector": CIVector(x: 0.02, y: 0.02, z: 0, w: 0),
            "inputBiasVector": CIVector(x: 0.2, y: 0.2, z: 0.2, w: 0)])
        func noise(_ i: CIImage, _ x: Int, _ y: Int) -> Double {
            var px = [Float](repeating: 0, count: 40 * 40 * 4)
            c.render(i, toBitmap: &px, rowBytes: 640, bounds: CGRect(x: x, y: y, width: 40, height: 40), format: .RGBAf, colorSpace: sRGB)
            let v = stride(from: 0, to: px.count, by: 4).map { Double(px[$0]) }, m = v.reduce(0, +) / 1600
            return (v.map { ($0 - m) * ($0 - m) }.reduce(0, +) / 1600).squareRoot()
        }
        let (gjob, gimage, _) = try AIPicture.here(speck, strokes: [mark], all: [mark], context: c)
        let gpatch = try AIPicture.patch(CIImage(cgImage: gimage).clampedToExtent().applyingGaussianBlur(sigma: 20).cropped(to: CGRect(x: 0, y: 0, width: 512, height: 512)), gjob, context: c)
        check(gpatch.grain != nil && gpatch.grainWidth == 4000, "grain is measured")
        var bare = gpatch; bare.grain = nil
        let own = noise(speck, 2500, 800), put = noise(AIPicture.laid([gpatch], on: speck), 1180, 2230), without = noise(AIPicture.laid([bare], on: speck), 1180, 2230)
        check(put > own * 0.6 && put < own * 1.5 && without < own * 0.4, "as much grain as around it: \(own), \(put), without \(without)")
        AIPatchStore.delete([gpatch.id])
        // Extend: half as wide again; Reframe: tilted
        for service in AIService.allCases {
            var wide = EditState(); wide.crop = CGRect(x: -0.25, y: 0, width: 1.5, height: 1)
            var tilted = EditState(); tilted.straighten = 12; tilted.perspH = 0.5
            for (s, name) in [(wide, "extend"), (tilted, "reframe")] {
                let canvas = AICanvas(s), size = canvas.size(e.size)
                let job = try AIPicture.job(photo, canvas: canvas, service: service, quality: .fast, key: "not-a-real-key-0123456789", own: mine(service), context: c)
                let files = sent(try job.call(job.models.last!), service)
                check(files.count == 2, "photo and mask")
                let p = CIImage(data: files[0])!, m = CIImage(data: files[1])!
                check(p.extent == m.extent && p.extent.size == CGSize(width: job.region.width, height: job.region.height), "same size")
                let mid = at(m, 0.5, 0.5)
                check(service.maskIsPicture ? mid.r < 0.05 : mid.a > 0.95, "\(name): the photo stays \(mid)")
                let r = job.region.rect, side = at(m, (20 - r.minX) / r.width, (size.height / 2 - r.minY) / r.height)
                if name == "extend" { check(service.maskIsPicture ? side.r > 0.95 : side.a < 0.05, "what is beside it is free \(side)") }
                if service == .custom, name == "extend" { both(files[1], free: ((20 - r.minX) / r.width, 0.5), kept: (0.5, 0.5)) }
                let patch = try AIPicture.patch(c.pngRepresentation(of: fill(0.1, 0.7, 0.2, p.extent), format: .RGBA8, colorSpace: sRGB)!, job, context: c)
                let done = AIPicture.laid([patch], on: photo)
                var after = EditState(); after.patches = [patch]
                check(done.extent == CGRect(origin: .zero, size: size) && after.canvasSize(e.size) == size, "\(name): the canvas is the new photo \(done.extent)")
                if name == "extend" {
                    check(size == CGSize(width: 6000, height: 3000), "size \(size)")
                    check(like(at(done, 1.0 / 6 + 0.3 * 4 / 6, 0.25), 0.8, 0.1, 0.1, 0.01) && like(at(done, 1.0 / 6 + 0.8 * 4 / 6, 0.5), 0.2, 0.3, 0.7, 0.01), "the photo's own pixels")
                    check(like(at(done, 1.0 / 6 + 0.1, 0.001), 0.5, 0.5, 0.5, 0.01), "no soft edge where nothing follows")
                    let new = at(done, 0.05, 0.5)
                    check(new.g > new.r * 2 && at(done, 0.999, 0.999).a > 0.99, "the new part \(new)")
                } else {
                    check(like(at(done, 0.5, 0.5), 0.5, 0.5, 0.5, 0.02), "the photo's own pixels \(at(done, 0.5, 0.5))")
                    let corner = at(done, 0.004, 0.004)
                    check(corner.g > corner.r * 2, "no empty corner \(corner)")
                }
                let preview = AIPicture.laid([patch], on: photo.transformed(by: CGAffineTransform(scaleX: 0.25, y: 0.25)))
                check(abs(preview.extent.width - size.width / 4) <= 1, "preview")
                AIPatchStore.delete([patch.id])
            }
        }
        // around something: the inside counts too
        let ring = CleanStroke(points: (0..<40).map { CGPoint(x: 0.5 + 0.2 * cos(Double($0) / 40 * 6.28), y: 0.5 + 0.2 * sin(Double($0) / 40 * 6.28)) }, width: 0.02, filled: true)
        let m = CIImage(cgImage: AIMask.gray([ring], photo: CGSize(width: 1000, height: 1000), rect: CGRect(x: 0, y: 0, width: 1000, height: 1000), width: 200, height: 200)!)
        check(at(m, 0.5, 0.5).r > 0.95 && at(m, 0.1, 0.1).r < 0.05, "circle")
        check(!AIPatchStore.has([AIPatch(id: "../library.sqlite", area: .zero, strokes: [])]), "only its own names")
    }

    static func mine(_ s: AIService) -> AIOwn? { s.graded ? nil : AIOwn(model: .suggested, base: s == .custom ? URL(string: "http://127.0.0.1:1/v1")! : nil) }

    /// As the file has it, nothing multiplied: the free part is white although it is see-through, the kept part black and solid.
    static func both(_ png: Data, free: (Double, Double), kept: (Double, Double)) {
        let cg = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(png as CFData, nil)!, 0, nil)!
        check(cg.alphaInfo == .last && cg.bitsPerPixel == 32, "straight alpha \(cg.alphaInfo.rawValue)")
        let d = cg.dataProvider!.data! as Data
        func px(_ p: (Double, Double)) -> [UInt8] {
            let i = Int(p.1 * Double(cg.height - 1)) * cg.bytesPerRow + Int(p.0 * Double(cg.width - 1)) * 4
            return Array(d[i..<i + 4])
        }
        let f = px(free), k = px(kept)
        check(f[0] > 245 && f[1] > 245 && f[2] > 245 && f[3] < 10, "free: white and see-through \(f)")
        check(k[0] < 10 && k[1] < 10 && k[2] < 10 && k[3] > 245, "kept: black and solid \(k)")
    }

    /// The pictures inside a request
    static func sent(_ call: AICall, _ s: AIService) -> [Data] {
        if s == .google {
            let o = try! JSONSerialization.jsonObject(with: call.body!) as! [String: Any]
            let parts = (o["contents"] as! [[String: Any]])[0]["parts"] as! [[String: Any]]
            return parts.compactMap { ($0["inline_data"] as? [String: String])?["data"] }.compactMap { Data(base64Encoded: $0) }
        }
        if s == .openRouter {
            let o = try! JSONSerialization.jsonObject(with: call.body!) as! [String: Any]
            return (o["input_references"] as! [[String: Any]]).compactMap { ($0["image_url"] as? [String: String])?["url"]?.split(separator: ",").last }.compactMap { Data(base64Encoded: String($0)) }
        }
        var out: [Data] = [], rest = call.body![...]
        while let a = rest.range(of: Data("Content-Type: image/png\r\n\r\n".utf8)), let b = rest.range(of: Data("\r\n--fotos-".utf8), in: a.upperBound..<rest.endIndex) {
            out.append(Data(rest[a.upperBound..<b.lowerBound])); rest = rest[b.upperBound...]
        }
        // the owner's server gets the mask under two names
        if s == .custom, out.count == 3 { check(out[1] == out[2], "the same mask"); out.removeLast() }
        return out
    }
}
#endif
