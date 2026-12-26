import Foundation

/// Editing with an AI service and the owner's own key: which part of the photo is sent, the request, the answer.
/// Foundation only: runs in scripts/check-ai.swift. The key goes to the service it belongs to and nowhere else.
enum AIService: String, CaseIterable, Identifiable, Sendable {
    case google, openAI, openRouter
    /// Any server that speaks OpenAI's format for editing pictures: the owner types its address
    case custom
    var id: String { rawValue }
    var title: String {
        switch self { case .google: "Google Gemini"; case .openAI: "OpenAI"; case .openRouter: "OpenRouter"; case .custom: "Custom" }
    }
    var company: String {
        switch self { case .google: "Google"; case .openAI: "OpenAI"; case .openRouter: "OpenRouter"; case .custom: "The server" }
    }
    /// nil: only the owner knows (`AIOwn.base`)
    var host: String? {
        switch self { case .google: "generativelanguage.googleapis.com"; case .openAI: "api.openai.com"; case .openRouter: "openrouter.ai"; case .custom: nil }
    }
    /// Where the owner makes a key
    var keyPage: URL? {
        switch self {
        case .google: URL(string: "https://aistudio.google.com/apikey")
        case .openAI: URL(string: "https://platform.openai.com/api-keys")
        case .openRouter: URL(string: "https://openrouter.ai/settings/keys")
        case .custom: nil
        }
    }
    /// The app knows the models and offers Fast and High Quality. Otherwise the owner picks one model.
    var graded: Bool { self == .google || self == .openAI }
    /// The marks go along as a second, black and white picture that the words explain
    var maskIsPicture: Bool { self == .google || self == .openRouter }

    /// Newest first; the others step in when it is overloaded or this key may not use it.
    func models(_ q: AIQuality) -> [String] {
        switch (self, q) {
        case (.google, .fast): ["gemini-nano-banana-3", "gemini-nano-banana-2.1", "gemini-3.1-flash-lite-image"]
        case (.google, .best): ["gemini-nano-banana-3", "gemini-nano-banana-2.1", "gemini-3-pro-image"]      // the last costs several times as much
        case (.openAI, .fast): ["gpt-image-2.6-flare"]
        case (.openAI, .best): ["gpt-image-2.6-sunburst", "gpt-image-2.6-flare"]
        case (.openRouter, _), (.custom, _): []
        }
    }
    /// Google's newest one is told how long to think, and keeps to a mask by itself.
    static func thinks(_ model: String) -> Bool { model == "gemini-nano-banana-3" }
    func headers(_ key: String) -> [String: String] {
        key.isEmpty ? [:] : self == .google ? ["x-goog-api-key": key] : ["Authorization": "Bearer " + key]
    }
    /// A key as it is pasted: no spaces or line breaks around it, nothing that could not stand in a header
    static func clean(_ key: String) -> String? {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return k.count >= 16 && k.count <= 500 && k.utf8.allSatisfy { $0 > 32 && $0 < 127 } ? k : nil
    }
}

enum AIQuality: String, CaseIterable, Identifiable, Sendable {
    case fast, best
    var id: String { rawValue }
    var title: String { self == .fast ? "Fast" : "High Quality" }
}

/// The model the owner picked, and for a server of their own its address.
struct AIOwn: Equatable, Sendable {
    var model: AIModel
    var base: URL?
}

/// Kept in UserDefaults: new fields must be Optional.
struct AIModel: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var name: String?
    /// The sizes it knows ("1K", "2K", …), nil = not told
    var sizes: [String]?
    /// How finely it can work ("low", "medium", …), nil = not told
    var qualities: [String]?
    var title: String {
        let n = name ?? id
        // "Google: Nano Banana 3"
        return n.range(of: ": ").map { String(n[$0.upperBound...]) } ?? n
    }

    /// For a button
    var short: String { title.count > 22 ? title.prefix(21).trimmingCharacters(in: .whitespaces) + "…" : title }

    static let suggested = AIModel(id: "google/gemini-nano-banana-3", name: "Google: Nano Banana 3", sizes: ["1K", "2K", "4K"])

    private static func list(_ data: Data) -> [[String: Any]] {
        ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["data"] as? [[String: Any]] ?? []
    }
    /// What OpenRouter offers, only what can do the work here: takes the photo and the marks, knows the shapes that are asked
    /// for, and gives back pixels. A model that takes pictures only as an example of a style is no help.
    static func openRouter(_ data: Data) -> [AIModel] {
        list(data).compactMap { m in
            guard let id = m["id"] as? String, let can = m["supported_parameters"] as? [String: Any], !id.contains("-styles") else { return nil }
            func values(_ k: String) -> [String]? { (can[k] as? [String: Any])?["values"] as? [String] }
            guard ((can["input_references"] as? [String: Any])?["max"] as? Int ?? 0) >= 2, values("output_format") != ["svg"],
                  let shapes = values("aspect_ratio"), Set(AIRegion.common.map(\.name)).isSubset(of: shapes) else { return nil }
            return AIModel(id: id, name: m["name"] as? String, sizes: values("resolution"), qualities: values("quality"))
        }
    }
    /// What any other server says it has
    static func plain(_ data: Data) -> [AIModel] {
        var seen = Set<String>()
        return list(data).compactMap { $0["id"] as? String }.filter { !$0.isEmpty && seen.insert($0).inserted }.map { AIModel(id: $0) }
    }
}

/// The address of the owner's server, as typed.
enum AIAddress {
    /// nil: not an address, or one where key and photo would travel openly through the internet
    static func parse(_ typed: String) -> URL? {
        var t = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= 500, t.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else { return nil }
        if !t.contains("://") {
            guard let host = URLComponents(string: "http://" + t)?.host else { return nil }
            t = (isLocal(host) ? "http://" : "https://") + t
        }
        guard var c = URLComponents(string: t), let host = c.host, !host.isEmpty, c.user == nil, c.password == nil, c.query == nil, c.fragment == nil else { return nil }
        c.scheme = c.scheme?.lowercased()
        var path = c.path
        while path.hasSuffix("/") { path.removeLast() }
        // copied from an example, with the last part still on it
        for end in ["/images/edits", "/images/generations", "/chat/completions", "/models"] where path.hasSuffix(end) { path.removeLast(end.count) }
        c.path = path.isEmpty ? "/v1" : path
        guard let u = c.url, allows(u) else { return nil }
        return u
    }
    /// Without https only in the owner's own network
    static func allows(_ u: URL) -> Bool {
        guard let host = u.host, !host.isEmpty else { return false }
        return u.scheme == "https" || u.scheme == "http" && isLocal(host)
    }
    /// A name without a dot, Bonjour, and the addresses that are not on the internet (100.64…: a private network like Tailscale)
    static func isLocal(_ host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if h.contains(":") {
            return h == "::1" || h.hasPrefix("fe8") || h.hasPrefix("fe9") || h.hasPrefix("fea") || h.hasPrefix("feb") || h.hasPrefix("fc") || h.hasPrefix("fd")
        }
        let parts = h.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        if parts.count == 1 { return h.first?.isLetter == true }       // "134744072" is an address too, and not a local one
        if parts.count == 4, parts.allSatisfy({ !$0.isEmpty && $0.count <= 3 && $0.allSatisfy { $0.isASCII && $0.isNumber } && (Int($0) ?? 256) < 256 && ($0 == "0" || !$0.hasPrefix("0")) }) {
            let n = parts.map { Int($0)! }
            return n[0] == 10 || n[0] == 127 || n[0] == 192 && n[1] == 168 || n[0] == 172 && (16...31).contains(n[1])
                || n[0] == 169 && n[1] == 254 || n[0] == 100 && (64...127).contains(n[1])
        }
        return h.hasSuffix(".local") && h.count > 6
    }
}

struct AICall: Equatable, Sendable {
    var method = "POST"
    var url: URL
    var headers: [String: String]
    var body: Data?
}

struct AIFailure: LocalizedError, Equatable {
    enum Kind: Equatable, Sendable { case key, refused, limit, declined, busy, other }
    var kind: Kind
    var text: String
    var errorDescription: String? { text }
}

/// The part of the photo that is sent, in pixels of the photo (y runs down), and the size of the picture that comes back.
/// It may reach over the edge of the photo when the service offers no fitting shape; that part is thrown away again.
struct AIRegion: Equatable, Sendable {
    var rect: CGRect
    var width: Int
    var height: Int
    /// Google's name of the shape
    var ratio: String

    /// For the model on this iPhone: it sees 512 × 512 points, so what is marked gets as little around it as is good for it.
    static func here(photo: CGSize, marked: CGRect) -> AIRegion {
        let W = max(1, photo.width), H = max(1, photo.height), side = max(512, max(marked.width, marked.height) * 2)
        let w = min(W, side), h = min(H, side)
        return AIRegion(rect: CGRect(x: min(max(0, marked.midX - w / 2), W - w), y: min(max(0, marked.midY - h / 2), H - h), width: w, height: h),
                        width: 512, height: 512, ratio: "")
    }

    /// Shapes both services offer, widest first
    static let shapes: [(name: String, w: Double, h: Double)] = [("3:2", 3, 2), ("1:1", 1, 1), ("2:3", 2, 3)]
    /// What nearly every model at OpenRouter knows
    static let common: [(name: String, w: Double, h: Double)] = [("16:9", 16, 9), ("3:2", 3, 2), ("4:3", 4, 3), ("1:1", 1, 1), ("3:4", 3, 4), ("2:3", 2, 3), ("9:16", 9, 16)]
    private static let whole: [(name: String, w: Double, h: Double)] =
        [("21:9", 21, 9), ("16:9", 16, 9), ("3:2", 3, 2), ("4:3", 4, 3), ("5:4", 5, 4), ("1:1", 1, 1), ("4:5", 4, 5), ("3:4", 3, 4), ("2:3", 2, 3), ("9:16", 9, 16)]

    /// marked = nil: the whole photo. Otherwise as little as possible around the marked part: less of the photo leaves the
    /// iPhone, and what comes back is as sharp as the photo.
    static func plan(photo: CGSize, marked: CGRect?, for service: AIService) -> AIRegion {
        let W = max(1, Double(photo.width)), H = max(1, Double(photo.height))
        if let m = marked {
            let w0 = Double(m.width), h0 = Double(m.height)
            // enough around it to go on with the surroundings
            let room = max(w0, h0) * 0.5
            let left = max(0, Double(m.minX) - room), right = min(W, Double(m.maxX) + room)
            let top = max(0, Double(m.minY) - room), bottom = min(H, Double(m.maxY) + room)
            let w = max(1, right - left), h = max(1, bottom - top)
            var best: (rect: CGRect, name: String)?
            for s in shapes {
                let k = max(w / s.w, h / s.h, 1024 / min(s.w, s.h))
                var a = s.w * k, b = s.h * k
                // a small photo: the largest that still fits, if the marked part stays inside
                if a > W || b > H { let f = min(W / a, H / b); a *= f; b *= f }
                guard a >= w - 0.5, b >= h - 0.5 else { continue }
                if let r = best?.rect, Double(r.width * r.height) <= a * b { continue }
                let x = min(max(0, (left + right - a) / 2), W - a), y = min(max(0, (top + bottom - b) / 2), H - b)
                best = (CGRect(x: x, y: y, width: a, height: b), s.name)
            }
            if let b = best {
                let long = Double(max(b.rect.width, b.rect.height)), step = long <= 1700 || service == .custom ? 1.0 : 1.5     // a server at home has less to work with
                let short = 1024 * step, far = b.name == "1:1" ? short : 1536 * step
                return AIRegion(rect: b.rect, width: Int(b.name == "2:3" ? short : far), height: Int(b.name == "3:2" ? short : far), ratio: b.name)
            }
        }
        if service == .openAI || service == .custom {
            // any shape up to 3:1, edges divisible by 16, at least 655,360 and here at most about 3.6 million pixels
            let a = max(W, H / 3), b = max(H, W / 3)
            let area = service == .custom ? 1_100_000 : min(3_600_000, max(1_100_000, a * b)), k = (area / (a * b)).squareRoot()
            func edge(_ v: Double) -> Int { min(3840, max(16, Int((v * k / 16).rounded()) * 16)) }
            return AIRegion(rect: CGRect(x: (W - a) / 2, y: (H - b) / 2, width: a, height: b), width: edge(a), height: edge(b), ratio: "")
        }
        // the shape that adds the least
        let fit = (service == .openRouter ? common : whole).map { s -> (rect: CGRect, name: String) in
            let k = max(W / s.w, H / s.h), a = s.w * k, b = s.h * k
            return (CGRect(x: (W - a) / 2, y: (H - b) / 2, width: a, height: b), s.name)
        }.min { $0.rect.width * $0.rect.height < $1.rect.width * $1.rect.height }!
        let k = min(1, 2048 / Double(max(fit.rect.width, fit.rect.height)))
        return AIRegion(rect: fit.rect, width: max(1, Int((Double(fit.rect.width) * k).rounded())), height: max(1, Int((Double(fit.rect.height) * k).rounded())), ratio: fit.name)
    }
}

/// What the service is told about how to work, for each kind of edit. The owner may write their own.
struct AIWords: Equatable, Sendable {
    enum Kind: String, CaseIterable, Identifiable, Sendable {
        case remove, change, extend
        var id: String { rawValue }
    }
    /// Only what the owner changed: whoever keeps the app's words gets better ones with an update
    var own: [Kind: String] = [:]
    static let limit = 2000

    subscript(_ k: Kind) -> String { own[k] ?? Self.standard(k) }

    /// nil: nothing of their own (empty, or the same as the app's)
    static func clean(_ t: String, _ k: Kind) -> String? {
        let t = String(t.trimmingCharacters(in: .whitespacesAndNewlines).prefix(limit))
        return t.isEmpty || t == standard(k) ? nil : t
    }
    static func standard(_ k: Kind) -> String {
        let keep = "Keep the perspective, light, colors, sharpness and grain, and keep every person looking exactly the same. Do not add text, borders or watermarks."
        return switch k {
        case .remove: "Remove everything in the marked area and continue the surroundings there, so that it looks as if nothing had ever been there. Do not put anything new in its place. " + keep
        case .change: "Let the change blend in with the rest of the photo. " + keep
        case .extend: "Continue the scene naturally beyond the edges of the photo, as if the camera had seen more of it. Do not add new people. " + keep
        }
    }
}

enum AIEdit {
    /// How the marked part is called: every service is told of it in its own way
    private static func area(_ service: AIService, _ model: String) -> String {
        if service == .custom || service == .google && AIService.thinks(model) { return "the masked area" }
        return service.maskIsPicture ? "the area that is white in the second image, a mask of the same size" : "the transparent area of the mask"
    }

    /// What the service is asked for. `text` is what the owner typed (nil or empty = take the marked part away). The owner's own
    /// instructions stand between what the app itself has to say: which part may change, and that the photo stays where it is.
    static func prompt(_ text: String?, marked: Bool, for service: AIService, model: String = "", words: AIWords = AIWords()) -> String {
        let wish = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let end = "Keep the same framing and size. Return only the edited photo."
        guard marked else {
            return "Edit this photo: \(wish)\nChange only what this asks for and leave everything else exactly as it is. \(words[.change])\n\(end)"
        }
        let area = area(service, model)
        let first = service.maskIsPicture && !(service == .google && AIService.thinks(model)) ? "The first image is a photo. " : ""
        let rest = "Leave everything outside that area exactly as it is. \(end)"
        return wish.isEmpty ? "\(first)The marked area is \(area).\n\(words[.remove])\n\(rest)" : "\(first)Change only \(area), like this: \(wish)\n\(words[.change])\n\(rest)"
    }

    /// Extend and Reframe: the photo lies on a larger canvas, what is around it has to be made up.
    static func surroundings(for service: AIService, model: String = "", words: AIWords = AIWords()) -> String {
        let area = area(service, model)
        let first = service.maskIsPicture && !(service == .google && AIService.thinks(model)) ? "The first image is a photo on a larger gray canvas. " : "The image is a photo on a larger gray canvas. "
        return "\(first)Fill \(area). Nothing gray may be left.\n\(words[.extend])\nKeep the photo itself exactly where and as it is, with the same framing and size. Return only the finished photo."
    }

    /// photo and mask show the same region in the same size. Google: photo JPEG, mask white on black. OpenAI: both PNG, mask
    /// see-through where the photo may change. OpenRouter: like Google. A server of the owner's: like OpenAI, but the mask is also
    /// white where the photo may change (`AIMask.both`): some look at the one, some at the other.
    /// plain: only what OpenAI itself knows, for servers that refuse the rest.
    static func call(_ service: AIService, model: String, quality: AIQuality, key: String, photo: Data, mask: Data?, prompt: String, region: AIRegion,
                     own: AIOwn? = nil, plain: Bool = false, boundary: String = "fotos-" + UUID().uuidString) throws -> AICall {
        var headers = service.headers(key)
        switch service {
        case .google:
            func part(_ d: Data) -> [String: Any] {
                ["inline_data": ["mime_type": d.starts(with: [0x89, 0x50]) ? "image/png" : "image/jpeg", "data": d.base64EncodedString()]]
            }
            if AIService.thinks(model) {
                func image(_ d: Data, _ type: String?) -> [String: Any] {
                    var p: [String: Any] = ["inlineData": ["mimeType": d.starts(with: [0x89, 0x50]) ? "image/png" : "image/jpeg", "data": d.base64EncodedString()]]
                    if let type { p["imageMetadata"] = ["referenceType": type] }
                    return p
                }
                let long = max(region.width, region.height)
                var shape = ["imageSize": quality == .best && long >= 2048 ? "4K" : long > 1536 ? "2K" : "1K"]
                // with a mask the answer has the photo's shape
                if mask == nil { shape["aspectRatio"] = region.ratio }
                let parts = [image(photo, mask == nil ? nil : "BASE_IMAGE")] + (mask.map { [image($0, "MASK")] } ?? []) + [["text": prompt]]
                let body: [String: Any] = ["contents": [["parts": parts]],
                                           "generationConfig": ["responseModalities": ["TEXT", "IMAGE"], "thinkingConfig": ["thinkingLevel": quality == .best ? "MEDIUM" : "MINIMAL"], "imageConfig": shape]]
                headers["Content-Type"] = "application/json"
                return AICall(url: URL(string: "https://\(service.host!)/v1beta/models/\(model):generateContent")!, headers: headers,
                              body: try JSONSerialization.data(withJSONObject: body))
            }
            var parts: [[String: Any]] = [["text": prompt], part(photo)]
            if let mask { parts.append(part(mask)) }
            let long = max(region.width, region.height)
            let size = quality == .best && long >= 2048 ? "4K" : long > 1536 ? "2K" : "1K"
            let body: [String: Any] = ["contents": [["parts": parts]],
                                       "generationConfig": ["responseModalities": ["TEXT", "IMAGE"], "imageConfig": ["aspectRatio": region.ratio, "imageSize": size]]]
            headers["Content-Type"] = "application/json"
            return AICall(url: URL(string: "https://\(service.host!)/v1/models/\(model):generateContent")!, headers: headers,
                          body: try JSONSerialization.data(withJSONObject: body))
        case .openRouter:
            func image(_ d: Data) -> [String: Any] {
                ["type": "image_url", "image_url": ["url": "data:image/" + (d.starts(with: [0x89, 0x50]) ? "png" : "jpeg") + ";base64," + d.base64EncodedString()]]
            }
            var body: [String: Any] = ["model": model, "prompt": prompt, "input_references": [image(photo)] + (mask.map { [image($0)] } ?? []), "aspect_ratio": region.ratio]
            // only a size the model knows: others are refused
            if let sizes = own?.model.sizes, let size = (max(region.width, region.height) > 1536 ? ["2K", "1K"] : ["1K", "2K"]).first(where: sizes.contains) { body["resolution"] = size }
            // left to itself a model may take the dearest
            if own?.model.qualities?.contains("medium") == true { body["quality"] = "medium" }
            headers["Content-Type"] = "application/json"
            return AICall(url: URL(string: "https://\(service.host!)/api/v1/images")!, headers: headers, body: try JSONSerialization.data(withJSONObject: body))
        case .openAI, .custom:
            let base = service == .openAI ? URL(string: "https://\(service.host!)/v1")! : own?.base
            guard let base else { throw AIFailure(kind: .key, text: "Add the address of your server first.") }
            var d = Data()
            func field(_ name: String, _ value: String) {
                d.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
            }
            func file(_ name: String, _ file: String, _ data: Data) {
                d.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"; filename=\"\(file)\"\r\nContent-Type: image/png\r\n\r\n".utf8))
                d.append(data); d.append(Data("\r\n".utf8))
            }
            field("model", model); field("prompt", prompt); field("size", "\(region.width)x\(region.height)"); field("output_format", "png")
            if service == .openAI {
                // Left out, OpenAI picks: a picture may then cost ten times another. And it plans as much as it can, which changes more than was asked for.
                field("quality", quality == .best ? "high" : "medium"); field("complexity", quality == .best ? "medium" : "low")
            }
            file("image[]", "photo.png", photo)
            if let mask { file("mask", "mask.png", mask) }
            if service == .custom, !plain {
                field("response_format", "b64_json")                            // LocalAI would send a link
                if let mask { file("mask_image", "mask.png", mask) }            // its name at vLLM-Omni
            }
            d.append(Data("--\(boundary)--\r\n".utf8))
            headers["Content-Type"] = "multipart/form-data; boundary=" + boundary
            return AICall(url: base.appendingPathComponent("images/edits"), headers: headers, body: d)
        }
    }

    /// Asks for the model's description (OpenRouter: the key's, a server of the owner's: its models): free, and tells whether the key works.
    static func test(_ service: AIService, quality: AIQuality, key: String, base: URL? = nil) -> AICall {
        let url: URL? = switch service {
        case .google, .openAI: URL(string: "https://\(service.host!)/v1/models/\(service.models(quality)[0])")
        case .openRouter: URL(string: "https://openrouter.ai/api/v1/key")
        case .custom: base?.appendingPathComponent("models")
        }
        return AICall(method: "GET", url: url ?? URL(string: "about:blank")!, headers: service.headers(key))
    }
    /// Everybody may read this list, no key needed.
    static let openRouterModels = AICall(method: "GET", url: URL(string: "https://openrouter.ai/api/v1/images/models")!, headers: [:])

    /// Where a request may go: to the services by their names, and to the owner's server, there never openly through the internet.
    static func mayGo(_ service: AIService, _ url: URL, base: URL?) -> Bool {
        guard let host = service.host else {
            guard let base, AIAddress.allows(url) else { return false }
            return url.scheme == base.scheme && url.host == base.host && url.port == base.port
        }
        return url.scheme == "https" && url.host == host
    }

    /// Whether a server that said no may say yes to exactly what OpenAI knows.
    static func triesPlain(_ service: AIService, status: Int, kind: AIFailure.Kind) -> Bool {
        service == .custom && kind == .other && (status == 400 || status == 422)
    }

    enum Step: Equatable { case again(after: Double), other, stop }
    /// After an answer without a picture. tried: how often this model was asked; more: there is another one. What the
    /// service calls overloaded passes within seconds, or with another model; everything else does not.
    static func step(status: Int, kind: AIFailure.Kind, tried: Int, more: Bool) -> Step {
        if [408, 500, 502, 503, 504, 529].contains(status) {
            return tried < (more ? 2 : 3) ? .again(after: tried == 1 ? 1.5 : 4) : more ? .other : .stop
        }
        return more && (status == 404 || status == 403 || kind == .limit) ? .other : .stop
    }

    /// The picture in the answer.
    static func picture(_ service: AIService, status: Int, _ data: Data) throws -> Data {
        if let f = failure(service, status: status, data) { throw f }
        let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        switch service {
        case .google:
            let first = (o["candidates"] as? [[String: Any]])?.first
            let parts = (first?["content"] as? [String: Any])?["parts"] as? [[String: Any]] ?? []
            for p in parts.reversed() where p["thought"] as? Bool != true {
                let inline = p["inlineData"] as? [String: Any] ?? p["inline_data"] as? [String: Any]
                if let s = inline?["data"] as? String, let d = Data(base64Encoded: s), !d.isEmpty { return d }
            }
            let reason = (o["promptFeedback"] as? [String: Any])?["blockReason"] as? String ?? first?["finishReason"] as? String ?? ""
            if !["", "STOP", "MAX_TOKENS", "NO_IMAGE", "IMAGE_OTHER", "OTHER", "BLOCK_REASON_UNSPECIFIED"].contains(reason) { throw declined(service) }
        case .openAI, .openRouter, .custom:
            if let s = (o["data"] as? [[String: Any]])?.first?["b64_json"] as? String, let d = Data(base64Encoded: s), !d.isEmpty { return d }
        }
        throw AIFailure(kind: .other, text: "\(service.company) sent no picture back. Try again, or mark a little more.")
    }

    private static func declined(_ s: AIService) -> AIFailure {
        AIFailure(kind: .declined, text: "\(s.company) declined to make this edit.")
    }

    /// nil = the service said yes. The service's own words are shown only where they help, and never with a key in them.
    static func failure(_ service: AIService, status: Int, _ data: Data) -> AIFailure? {
        guard !(200..<300).contains(status) else { return nil }
        let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], e = o?["error"] as? [String: Any]
        let said = e?["message"] as? String ?? o?["error"] as? String ?? o?["detail"] as? String ?? o?["message"] as? String ?? "", code = (e?["code"] as? String ?? "") + " " + (e?["type"] as? String ?? "")
        let reasons = (e?["details"] as? [[String: Any]] ?? []).compactMap { $0["reason"] as? String }
        let who = service.company
        if status == 401 || reasons.contains("API_KEY_INVALID") || said.contains("API key not valid") || code.contains("invalid_api_key") {
            return AIFailure(kind: .key, text: "\(who) doesn’t accept this key.")
        }
        if service == .custom { return own(status, harmless(said)) }
        if code.contains("moderation") || code.contains("content_policy") { return declined(service) }
        if code.contains("insufficient_quota") || code.contains("billing") || status == 402 {
            return AIFailure(kind: .limit, text: "Your \(who) account has no credit left for this. Add some there and try again.")
        }
        if status == 429 {
            return AIFailure(kind: .limit, text: "\(who) says the limit of this key is reached. Making pictures needs an account with billing; otherwise try again in a minute.")
        }
        if status >= 500 { return AIFailure(kind: .busy, text: "\(who)’s servers are overloaded right now (\(status)). This is not about your key. Try again in a few minutes.") }
        let words = harmless(said)
        if status == 403 || status == 404 {
            return AIFailure(kind: .refused, text: "\(who) doesn’t let this key edit pictures." + (words.isEmpty ? "" : " “\(words)”"))
        }
        return AIFailure(kind: .other, text: "\(who) couldn’t do this (\(status))." + (words.isEmpty ? "" : " “\(words)”"))
    }

    /// A server of the owner's: no account to speak of, and what it says is the best hint there is.
    private static func own(_ status: Int, _ words: String) -> AIFailure {
        let quote = words.isEmpty ? "" : " “\(words)”"
        switch status {
        case 402, 429: return AIFailure(kind: .limit, text: "The server doesn’t take more right now (\(status))." + quote)
        case 403: return AIFailure(kind: .refused, text: "The server doesn’t allow this." + quote)
        case 404, 405, 501: return AIFailure(kind: .refused, text: "The server can’t edit pictures at this address, or doesn’t know this model." + quote)
        case 502, 503, 504: return AIFailure(kind: .busy, text: "The server isn’t ready (\(status)). Try again in a moment." + quote)
        default: return AIFailure(kind: .other, text: "The server couldn’t do this (\(status))." + quote)
        }
    }

    /// Whether what came back has the shape that was asked for. Anything else would be laid over the photo distorted.
    static func fits(width: Int, height: Int, _ r: AIRegion) -> Bool {
        guard width > 0, height > 0, r.width > 0, r.height > 0 else { return false }
        return abs(Double(width) / Double(height) / (Double(r.width) / Double(r.height)) - 1) < 0.05
    }

    /// One short line; long words without a break could be a key
    static func harmless(_ s: String) -> String {
        let words = s.split(whereSeparator: \.isWhitespace).map { w -> String in
            let link = w.hasPrefix("https://")
            return (w.count > 30 && !link) || w.contains("sk-") || w.contains("AIza") || w.contains("key=") ? "…" : String(w)
        }
        let line = words.joined(separator: " ")
        return line.count > 200 ? String(line.prefix(200)) + "…" : line
    }
}

/// Marked with the finger: everything in 0…1 of the unedited photo, the width as part of the photo's width.
extension CleanStroke {
    /// A line that comes back to where it began is a circle around something: all of it is meant.
    /// Points in any even scale, `width` in the same.
    static func closes(_ p: [CGPoint], width: Double) -> Bool {
        guard p.count > 6, let a = p.first, let b = p.last else { return false }
        func d(_ a: CGPoint, _ b: CGPoint) -> Double { (Double(a.x - b.x) * Double(a.x - b.x) + Double(a.y - b.y) * Double(a.y - b.y)).squareRoot() }
        let length = zip(p, p.dropFirst()).reduce(0.0) { $0 + d($1.0, $1.1) }
        let xs = p.map { Double($0.x) }, ys = p.map { Double($0.y) }
        return d(a, b) < max(width * 1.5, length * 0.15) && min(xs.max()! - xs.min()!, ys.max()! - ys.min()!) > width * 1.5
    }

    /// What they cover, in pixels of a photo of this size (nil = nothing)
    static func box(_ strokes: [CleanStroke], in photo: CGSize) -> CGRect? {
        var x0 = Double.infinity, y0 = Double.infinity, x1 = -Double.infinity, y1 = -Double.infinity
        for s in strokes {
            let r = s.width * Double(photo.width) / 2
            for p in s.points {
                let x = Double(p.x) * Double(photo.width), y = Double(p.y) * Double(photo.height)
                x0 = min(x0, x - r); x1 = max(x1, x + r); y0 = min(y0, y - r); y1 = max(y1, y + r)
            }
        }
        x0 = max(0, x0); y0 = max(0, y0); x1 = min(Double(photo.width), x1); y1 = min(Double(photo.height), y1)
        return x1 > x0 && y1 > y0 ? CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0) : nil
    }
}
