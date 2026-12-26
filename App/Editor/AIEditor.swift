import SwiftUI
import UIKit
import CoreImage

/// The owner's own key for an AI service. The key lies in the Keychain of this iPhone only.
@MainActor @Observable
final class AIEditor {
    static let shared = AIEditor()
    var service: AIService { didSet { keep(service.rawValue, "ai.service"); look() } }
    var quality: AIQuality { didSet { UserDefaults.standard.set(quality.rawValue, forKey: "ai.quality") } }
    /// Everything the service needs is there: its key; for a server of the owner's its address and a model (many want no key)
    private(set) var hasKey = false
    /// OpenRouter: which of its models
    var routed: AIModel { didSet { keep(try? JSONEncoder().encode(routed), "ai.openRouter.model") } }
    /// The owner's server and the name of its model
    private(set) var address: URL?
    var customModel: String { didSet { keep(customModel, "ai.custom.model"); look() } }

    /// The picked model, where there is one to pick
    var own: AIOwn? {
        switch service {
        case .google, .openAI: nil
        case .openRouter: AIOwn(model: routed)
        case .custom: AIOwn(model: AIModel(id: customModel), base: address)
        }
    }
    /// The owner's own instructions
    private(set) var words = AIWords()
    func say(_ text: String, for k: AIWords.Kind) {
        words.own[k] = AIWords.clean(text, k)
        keep(words.own[k], "ai.words." + k.rawValue)
    }

    /// Who gets the photo, as the owner knows them
    var who: String { service == .custom ? address?.host ?? "your server" : service.company }
    var missing: String { service == .custom ? "Add the address of your server and a model first." : "Add your key first." }
    /// Who cleans up: the model on this iPhone, or the service. Not chosen yet: the iPhone, unless there is a key.
    var here: Bool {
        get { CleanModel.shared != nil && (!hasKey || (chosenHere ?? false)) }
        set { chosenHere = newValue; UserDefaults.standard.set(newValue, forKey: "ai.here") }
    }
    private var chosenHere = UserDefaults.standard.object(forKey: "ai.here") as? Bool

    #if DEBUG
    /// Tests: answers come from this iPhone (`AIClient`), nothing is sent.
    nonisolated static let sample = ProcessInfo.processInfo.environment["HR_TEST_AI"] == "sample"
    /// … or: no key yet, and any key typed is fine (kept for this run only)
    nonisolated static let anyKey = ProcessInfo.processInfo.environment["HR_TEST_AI"] == "key"
    private var typedKey: String?
    #endif

    private init() {
        let d = UserDefaults.standard
        service = d.string(forKey: "ai.service").flatMap(AIService.init) ?? .google
        quality = d.string(forKey: "ai.quality").flatMap(AIQuality.init) ?? .fast
        routed = d.data(forKey: "ai.openRouter.model").flatMap { try? JSONDecoder().decode(AIModel.self, from: $0) } ?? .suggested
        address = d.string(forKey: "ai.custom.address").flatMap(AIAddress.parse)
        customModel = d.string(forKey: "ai.custom.model") ?? ""
        for k in AIWords.Kind.allCases { words.own[k] = d.string(forKey: "ai.words." + k.rawValue).flatMap { AIWords.clean($0, k) } }
        look()
    }
    private func keep(_ v: Any?, _ name: String) {
        #if DEBUG
        if Self.anyKey { return }       // kept for this run only
        #endif
        UserDefaults.standard.set(v, forKey: name)
    }
    private static func name(_ s: AIService) -> String { "ai.key." + s.rawValue }
    private func look() { hasKey = key != nil }

    /// A key belongs to the address it was saved with: both are replaced or removed together, so it never goes to another server.
    func setServer(_ url: URL?, key: String?) -> Bool {
        guard set(nil, for: .custom) else { return false }
        address = url; keep(url?.absoluteString, "ai.custom.address")
        if url == nil { customModel = "" }
        let kept = key == nil || set(key, for: .custom)
        look()
        return kept
    }

    var key: String? {
        #if DEBUG
        if Self.sample { return "sample-key-for-tests" }
        #endif
        guard service == .custom else { return saved(service) }
        return address == nil || customModel.isEmpty ? nil : saved(.custom) ?? ""
    }
    /// The key of the owner's server, also while no model is picked
    var serverKey: String { saved(.custom) ?? "" }
    private func saved(_ s: AIService) -> String? {
        #if DEBUG
        if Self.anyKey { return typedKey }
        #endif
        return Keychain.get(Self.name(s))
    }
    /// true = kept
    func set(_ key: String?) -> Bool { set(key, for: service) }
    private func set(_ key: String?, for s: AIService) -> Bool {
        #if DEBUG
        if Self.anyKey { typedKey = key; look(); return true }
        #endif
        Keychain.set(key, for: Self.name(s))
        look()
        return Keychain.get(Self.name(s)) == key
    }
}

/// Talks to the AI service only: no cache, no cookies, and a redirect is not followed – the key would go along.
enum AIClient {
    private final class Stay: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }
    }
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil; c.httpCookieStorage = nil; c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.timeoutIntervalForRequest = 300; c.timeoutIntervalForResource = 1800      // a fine picture takes minutes
        return URLSession(configuration: c, delegate: Stay(), delegateQueue: nil)
    }()

    /// base: the owner's server, for `.custom`
    static func send(_ call: AICall, to service: AIService, base: URL? = nil) async throws -> (status: Int, data: Data) {
        #if DEBUG
        if AIEditor.anyKey { try await Task.sleep(for: .seconds(1)); return (200, Data()) }
        if AIEditor.sample { return try await sample(call) }
        #endif
        guard AIEdit.mayGo(service, call.url, base: base) else { throw URLError(.badURL) }
        var r = URLRequest(url: call.url)
        r.timeoutInterval = call.method == "GET" ? 20 : service == .custom ? 1200 : 300      // a computer at home may take a quarter of an hour
        r.httpMethod = call.method; r.httpBody = call.body
        for (k, v) in call.headers { r.setValue(v, forHTTPHeaderField: k) }
        let (d, answer) = try await session.data(for: r)
        return ((answer as? HTTPURLResponse)?.statusCode ?? 0, d)
    }

    /// Asks until there is a picture: again when the service is overloaded, then the next model.
    static func picture(_ service: AIService, _ job: AIJob, base: URL? = nil) async throws -> Data {
        var first: AIFailure?
        for (i, model) in job.models.enumerated() {
            var tried = 0
            asking: while true {
                try Task.checkCancellation()
                var answer = try await send(try job.call(model), to: service, base: base)
                if let plain = job.plain, let f = AIEdit.failure(service, status: answer.status, answer.data), AIEdit.triesPlain(service, status: answer.status, kind: f.kind) {
                    answer = try await send(try plain(model), to: service, base: base)
                }
                guard let f = AIEdit.failure(service, status: answer.status, answer.data) else {
                    return try AIEdit.picture(service, status: answer.status, answer.data)
                }
                tried += 1
                Log.note("ai edit: \(service == .custom ? "own server" : model) said \(answer.status)")
                if first == nil || first?.kind == .busy { first = f }
                switch AIEdit.step(status: answer.status, kind: f.kind, tried: tried, more: i + 1 < job.models.count) {
                case .again(let s): try await Task.sleep(for: .seconds(s * Double.random(in: 0.8...1.4)))
                case .other: break asking
                case .stop: throw first ?? f
                }
            }
        }
        throw first ?? AIFailure(kind: .other, text: "\(service.company) sent no picture back. Try again.")
    }

    #if DEBUG
    /// The photo that would have been sent comes back with its colours turned round.
    private static func sample(_ call: AICall) async throws -> (status: Int, data: Data) {
        try await Task.sleep(for: .seconds(2))
        guard let b = call.body, let o = try JSONSerialization.jsonObject(with: b) as? [String: Any],
              let parts = (o["contents"] as? [[String: Any]])?.first?["parts"] as? [[String: Any]],
              let s = (parts.compactMap { ($0["inlineData"] ?? $0["inline_data"]) as? [String: Any] }.first)?["data"] as? String, let d = Data(base64Encoded: s),
              let img = CIImage(data: d)?.applyingFilter("CIColorInvert"),
              let jpeg = CIContext().jpegRepresentation(of: img, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) else { return (500, Data()) }
        let answer: [String: Any] = ["candidates": [["content": ["parts": [["inlineData": ["mimeType": "image/jpeg", "data": jpeg.base64EncodedString()]]]], "finishReason": "STOP"]]]
        return (200, try JSONSerialization.data(withJSONObject: answer))
    }
    #endif
}

// MARK: - Settings

/// Which AI service edits photos, and what it needs: the owner's key, for OpenRouter also a model, for a server of their own its address.
/// The key's row changes only inside, and only once the keyboard is gone: a row that disappears together with its text field leaves the
/// keyboard's space empty.
struct AIEditingPage: View {
    @State private var ai = AIEditor.shared
    @State private var typed = ""
    @State private var typedAddress = ""
    @State private var typedModel = ""
    /// What the service offers, once it was asked
    @State private var models: [AIModel] = []
    @State private var busy = false
    @State private var message: String?
    @State private var removing = false
    @FocusState private var typing: Field?
    private enum Field { case key, address, model }

    var body: some View {
        List {
            Section {
                Picker("Service", selection: $ai.service) { ForEach(AIService.allCases) { Text($0.title).tag($0) } }
                    .disabled(busy).accessibilityIdentifier("ai.service")
                if ai.service == .custom { server; serverModel; serverKey } else { key }
                if ai.service == .openRouter { routedModel }
            } footer: { about }
            if ai.hasKey {
                Section { NavigationLink("Instructions") { AIWordsPage() }.accessibilityIdentifier("ai.words") }
            }
        }
        .navigationTitle("AI Editing")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: ai.service) { typed = ""; typedAddress = ""; typedModel = ""; models = [] }
        .task(id: ai.service) { await load() }
        .confirmationDialog(ai.service == .custom ? "Remove this server from the app?" : "Remove the key from this iPhone?", isPresented: $removing, titleVisibility: .visible) {
            Button(ai.service == .custom ? "Remove Server" : "Remove Key", role: .destructive) {
                if ai.service == .custom { _ = ai.setServer(nil, key: nil); models = [] } else { _ = ai.set(nil) }
            }
        } message: { Text("Photos you have already edited stay as they are.") }
        .alert("AI Editing", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(verbatim: message ?? "") }
    }

    @ViewBuilder private var about: some View {
        switch ai.service {
        case .google, .openAI:
            Text("\(ai.service.company) gets the part of the photo you mark, or all of it if you mark nothing, and bills your account there. The key stays on this iPhone.")
        case .openRouter:
            Text("OpenRouter passes the part of the photo you mark, or all of it if you mark nothing, on to the company that runs the model, and bills your account there. The key stays on this iPhone.")
        case .custom:
            Text("For a server that edits pictures in OpenAI’s format, such as LocalAI, stable-diffusion.cpp, vLLM-Omni or LiteLLM. It gets the part of the photo you mark, or all of it if you mark nothing. Outside your own network the address must begin with https. The key stays on this iPhone.")
        }
    }

    private var key: some View {
        HStack(spacing: 12) {
            if ai.hasKey {
                Text("API Key")
                Spacer()
                Label("Saved", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                Button("Remove", role: .destructive) { removing = true }.accessibilityIdentifier("ai.remove")
            } else {
                SecureField("API Key", text: $typed)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.done).onSubmit(save)
                    .focused($typing, equals: .key).disabled(busy)
                    .accessibilityIdentifier("ai.key")
                if busy { LoadingIndicator(diameter: 20) }
                else if AIService.clean(typed) != nil { Button("Save") { save() }.bold().accessibilityIdentifier("ai.save") }
                else if let page = ai.service.keyPage { Link("Get a Key", destination: page) }
            }
        }
        .buttonStyle(.borderless)
    }

    /// The chosen one stays in the list even when the service no longer has it, or the list is not there.
    private var routedModel: some View {
        Picker("Model", selection: $ai.routed) {
            ForEach(models.contains { $0.id == ai.routed.id } ? models.map { $0.id == ai.routed.id ? ai.routed : $0 } : [ai.routed] + models) { Text(verbatim: $0.title).tag($0) }
        }
        .pickerStyle(.navigationLink).disabled(busy).accessibilityIdentifier("ai.model")
    }

    // MARK: The owner's server

    private var server: some View {
        HStack(spacing: 12) {
            if let a = ai.address {
                Text("Address")
                Spacer()
                Text(verbatim: a.absoluteString).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Button("Remove", role: .destructive) { removing = true }.accessibilityIdentifier("ai.server.remove")
            } else {
                TextField("Address", text: $typedAddress, prompt: Text(verbatim: "http://192.168.1.10:8080/v1"))
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.next).onSubmit { typing = .model }
                    .focused($typing, equals: .address).disabled(busy)
                    .accessibilityIdentifier("ai.address")
            }
        }
        .buttonStyle(.borderless)
    }

    @ViewBuilder private var serverModel: some View {
        if ai.address != nil, !models.isEmpty {
            Picker("Model", selection: $ai.customModel) {
                if ai.customModel.isEmpty { Text("Choose").tag("") }
                else if !models.contains(where: { $0.id == ai.customModel }) { Text(verbatim: ai.customModel).tag(ai.customModel) }
                ForEach(models) { Text(verbatim: $0.id).tag($0.id) }
            }
            .pickerStyle(.navigationLink).accessibilityIdentifier("ai.model")
        } else if ai.address != nil {
            LabeledContent("Model", value: ai.customModel)
        } else {
            TextField("Model (the server’s list if empty)", text: $typedModel)
                .textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.next).onSubmit { typing = .key }
                .focused($typing, equals: .model).disabled(busy)
                .accessibilityIdentifier("ai.model.name")
        }
    }

    private var serverKey: some View {
        HStack(spacing: 12) {
            if ai.address != nil {
                Text("API Key")
                Spacer()
                if ai.serverKey.isEmpty { Text("None").foregroundStyle(.secondary) }
                else { Label("Saved", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
            } else {
                SecureField("API Key (if it needs one)", text: $typed)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.done).onSubmit(saveServer)
                    .focused($typing, equals: .key).disabled(busy)
                    .accessibilityIdentifier("ai.key")
                if busy { LoadingIndicator(diameter: 20) }
                else if !typedAddress.isEmpty { Button("Save") { saveServer() }.bold().accessibilityIdentifier("ai.save") }
            }
        }
        .buttonStyle(.borderless)
    }

    /// The lists change all the time: asked for whenever the page is open. Without an answer everything stays as it was.
    private func load() async {
        let service = ai.service
        var found: [AIModel] = []
        switch service {
        case .google, .openAI: return
        case .openRouter:
            if let r = try? await AIClient.send(AIEdit.openRouterModels, to: service), r.status == 200 { found = AIModel.openRouter(r.data) }
        case .custom:
            guard let base = ai.address else { return }
            if let r = try? await AIClient.send(AIEdit.test(service, quality: ai.quality, key: ai.serverKey, base: base), to: service, base: base), r.status == 200 { found = AIModel.plain(r.data) }
        }
        guard !Task.isCancelled, ai.service == service, !found.isEmpty else { return }
        models = found
        // the sizes it knows now
        if service == .openRouter, let now = found.first(where: { $0.id == ai.routed.id }), now != ai.routed { ai.routed = now }
    }

    /// Kept when it answers, or when it is only out of reach right now and the model is known.
    private func saveServer() {
        guard !busy, !typedAddress.isEmpty else { return }
        guard let base = AIAddress.parse(typedAddress) else {
            message = "This address can’t be used. Outside your own network it must begin with https. In your own network use the server’s IP address, or its name ending in .local."
            return
        }
        let key = typed.trimmingCharacters(in: .whitespacesAndNewlines), model = typedModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.count <= 500, key.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else { message = "The key has characters that can’t be in a key."; return }
        busy = true; typing = nil
        Task {
            defer { busy = false }
            try? await Task.sleep(for: .milliseconds(400))      // the keyboard is on its way out
            var note: String?, found: [AIModel] = []
            do {
                let r = try await AIClient.send(AIEdit.test(.custom, quality: ai.quality, key: key, base: base), to: .custom, base: base)
                if let f = AIEdit.failure(.custom, status: r.status, r.data) {
                    if f.kind == .key { message = key.isEmpty ? "The server needs a key." : f.text; Haptics.error(); return }
                    note = "The server is saved, but it didn’t name its models. " + f.text
                } else { found = AIModel.plain(r.data) }
            } catch { note = "The server is saved. It couldn’t be reached right now: \(error.localizedDescription)" }
            if model.isEmpty, found.isEmpty {
                message = "The server didn’t name its models" + (note == nil ? "." : ", or couldn’t be reached.") + " Check the address, or type the model’s name."
                Haptics.error(); return
            }
            guard ai.setServer(base, key: key.isEmpty ? nil : key) else { message = "The key couldn’t be saved in the Keychain."; return }
            ai.customModel = !model.isEmpty ? model : found.count == 1 ? found[0].id : ""
            models = found
            typed = ""; typedAddress = ""; typedModel = ""
            message = note ?? (ai.customModel.isEmpty ? "The server is saved. Now choose one of its models that can edit pictures." : nil)
            Haptics.success()
        }
    }

    /// A key the service refuses is not kept. Whether it may edit pictures shows only with the first edit.
    private func save() {
        guard !busy, let key = AIService.clean(typed) else { return }
        busy = true; typing = nil
        Task {
            defer { busy = false }
            let service = ai.service
            try? await Task.sleep(for: .milliseconds(400))      // the keyboard is on its way out
            var note: String?
            do {
                let r = try await AIClient.send(AIEdit.test(service, quality: ai.quality, key: key), to: service)
                if let f = AIEdit.failure(service, status: r.status, r.data) {
                    if f.kind == .key { message = f.text; Haptics.error(); return }
                    note = "The key is saved, but \(service.company) didn’t confirm that it may edit pictures. " + f.text
                }
            } catch { note = "The key is saved. It couldn’t be checked right now: \(error.localizedDescription)" }
            guard ai.set(key) else { message = "The key couldn’t be saved in the Keychain."; return }
            typed = ""; message = note
            Haptics.success()
        }
    }
}

/// What the service is told for each kind of edit, to change or to put back.
struct AIWordsPage: View {
    @State private var ai = AIEditor.shared
    @State private var typed: [AIWords.Kind: String] = [:]
    @FocusState private var typing: AIWords.Kind?

    var body: some View {
        List {
            ForEach(AIWords.Kind.allCases) { k in
                Section {
                    TextField("Instructions", text: text(k), axis: .vertical).lineLimit(3...14).focused($typing, equals: k)
                        .accessibilityIdentifier("ai.words." + k.rawValue)
                    if AIWords.clean(text(k).wrappedValue, k) != nil {
                        Button("Use Fotos’ Instructions") { typing = nil; typed[k] = AIWords.standard(k) }
                    }
                } header: { Text(name(k)).textCase(nil) } footer: {
                    if k == .extend { Text("Fotos always adds which part of the photo may change and that the rest stays in place.") }
                }
            }
        }
        .navigationTitle("Instructions")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .toolbar { ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done") { typing = nil } } }
        .onDisappear { for (k, t) in typed { ai.say(t, for: k) } }
    }
    private func text(_ k: AIWords.Kind) -> Binding<String> { Binding(get: { typed[k] ?? ai.words[k] }, set: { typed[k] = $0 }) }
    private func name(_ k: AIWords.Kind) -> LocalizedStringKey {
        switch k { case .remove: "Remove Something"; case .change: "Describe a Change"; case .extend: "Extend and Reframe" }
    }
}
