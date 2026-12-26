import SwiftUI

/// The Tools tab: what an AI service does with the owner's own key.
enum EditTool: String, CaseIterable, Identifiable {
    case clean, extend, reframe
    var id: String { rawValue }
    var title: String {
        switch self {
        case .clean: "Clean Up"
        case .extend: "Extend"
        case .reframe: "Reframe"
        }
    }
    var symbol: String {
        switch self {
        case .clean: "eraser"
        case .extend: Self.frame
        case .reframe: "move.3d"
        }
    }
    private static let frame = ["inset.filled.square.dashed", "square.dashed.inset.filled"].first { UIImage(systemName: $0) != nil } ?? "square.dashed"
}

/// Clean Up, Extend and Reframe on a page of their own, like Photos: ✕ leaves things as they were, ✓ keeps them.
struct EditToolPage: View {
    let tool: EditTool
    let session: EditSession
    let close: () -> Void
    @State private var ai = AIEditor.shared
    /// The settings when the page was opened
    @State private var opened: EditState
    /// Extend and Reframe: the new frame, not part of the photo yet
    @State private var draft: EditState?
    @State private var from: EditState?
    @State private var touching = false
    @State private var describing = false
    @State private var text = ""
    @State private var settings = false
    @State private var discard = false
    @State private var failure: AIFailure?
    /// A picture from Image Playground was saved
    @State private var playground = false
    @State private var work: Task<Void, Never>?
    @FocusState private var typing: Bool

    init(tool: EditTool, session: EditSession, close: @escaping () -> Void) {
        self.tool = tool; self.session = session; self.close = close
        _opened = State(initialValue: session.state)
    }

    private var wish: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Something was made on this page
    private var made: Bool { tool == .clean && (session.state.patches ?? []) != (opened.patches ?? []) }
    private var moved: Bool { draft != nil && draft != from }

    var body: some View {
        VStack(spacing: 0) {
            header
            if tool == .clean { quality.padding(.top, 15) }
            stage.padding(.top, tool == .clean ? 16 : 9)
            footer.frame(maxWidth: .infinity).frame(minHeight: 157, alignment: .top)
        }
        .ignoresSafeArea(.container, edges: .bottom)
        .onChange(of: session.cropShown, initial: true) { _, on in
            if on, tool != .clean, draft == nil { draft = session.state; from = session.state }
        }
        .onDisappear { work?.cancel() }
        .sheet(isPresented: $settings) {
            NavigationStack {
                AIEditingPage().toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "checkmark") { settings = false } } }
            }
        }
        .alert("AI Editing", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            if failure?.kind == .key || failure?.kind == .refused { Button("Open Settings") { settings = true } }
            // the service is down, the marks are still there: this iPhone can do it
            if tool == .clean, !ai.here, CleanModel.shared != nil, wish.isEmpty, !session.marks.isEmpty, failure?.kind == .busy || failure?.kind == .limit {
                Button("Use On Device") { ai.here = true; start() }
            }
            Button("OK", role: .cancel) {}
        } message: { Text(verbatim: failure?.text ?? "") }
        .alert("Saved as a New Photo", isPresented: $playground) { Button("OK", role: .cancel) {} } message: { Text("This photo stays as it is.") }
    }

    // MARK: Header

    private var header: some View {
        ZStack {
            // like Photos: the name goes once something was done
            Text(tool.title.uppercased()).font(.system(size: 15)).foregroundStyle(.secondary)
                .opacity(moved || made || !session.marks.isEmpty ? 0 : 1).animation(.easeInOut(duration: 0.2), value: moved || made || !session.marks.isEmpty)
            HStack(spacing: 2) {      // 12 pt between the circles
                circle("xmark", "Close") { if made { discard = true } else { close() } }
                    .accessibilityIdentifier("editor.tool.close")
                    .confirmationDialog("Discard what you changed here?", isPresented: $discard, titleVisibility: .visible) {
                        Button("Discard Changes", role: .destructive) { session.state = opened; close() }
                    }
                if tool == .clean {
                    circle("arrow.uturn.backward", "Undo") { Haptics.light(); session.undo() }
                        .disabled(session.cleaning || session.marks.isEmpty && !made).accessibilityIdentifier("editor.tool.undo")
                }
                Spacer(minLength: 0)
                if tool == .clean {
                    if ai.hasKey, !ai.here {
                        circle("character.cursor.ibeam", "Describe a Change") {
                            describing.toggle(); typing = describing
                            if !describing { text = "" }
                        }
                        .disabled(session.cleaning).accessibilityIdentifier("editor.clean.describe")
                    }
                    if made {
                        Button { close() } label: { Image(systemName: "checkmark").font(BarSize.topSymbol).foregroundStyle(.black).frame(width: BarSize.inTop, height: BarSize.inTop) }
                            .buttonStyle(.glassProminent).buttonBorderShape(.circle).tint(.yellow)
                            .disabled(session.cleaning).accessibilityLabel("Done").accessibilityIdentifier("editor.tool.done")
                    }
                } else if moved, !session.cleaning {
                    circle("arrow.uturn.backward", "Undo") { Haptics.light(); draft = from }
                }
            }
        }
        .frame(height: 44).padding(.horizontal, 16 - BarSize.slack)
    }
    private func circle(_ icon: String, _ name: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(BarSize.topSymbol).frame(width: BarSize.inTop, height: BarSize.inTop) }
            .buttonStyle(.glass).buttonBorderShape(.circle).accessibilityLabel(name)
    }

    /// Who does it: this iPhone, or the service with the owner's key
    private enum Way: Hashable { case here, fast, best, own }
    private var way: Binding<Way> {
        Binding(get: { ai.here ? .here : !ai.service.graded ? .own : ai.quality == .fast ? .fast : .best }, set: { w in
            guard w == .here || ai.hasKey else { settings = true; return }
            ai.here = w == .here
            if w == .fast || w == .best { ai.quality = w == .fast ? .fast : .best } else if w == .here { describing = false; text = "" }
        })
    }
    private var quality: some View {
        Menu {
            Picker("Quality", selection: way) {
                if CleanModel.shared != nil { row("On Device", "Private, works offline").tag(Way.here) }
                if ai.service.graded {
                    row(AIQuality.fast.title, "Quick touch-ups with \(ai.service.company)").tag(Way.fast)
                    row(AIQuality.best.title, "Best for detailed work").tag(Way.best)
                } else {
                    row(ai.own?.model.title ?? ai.service.title, "With \(ai.who)").tag(Way.own)
                }
            }
        } label: {
            HStack(spacing: 5) { Text(ai.here ? "On Device" : ai.service.graded ? ai.quality.title : ai.own?.model.short ?? ai.service.title); Image(systemName: "chevron.up.chevron.down").font(.system(size: 11, weight: .semibold)) }
                .font(.system(size: 15, weight: .medium)).fixedSize()
        }
        .buttonStyle(.glass).buttonBorderShape(.capsule).controlSize(.small)
        .accessibilityIdentifier("editor.clean.way")
        .frame(height: 30).disabled(session.cleaning).opacity(cleans ? 1 : 0)
    }
    private func row(_ title: String, _ about: String) -> some View { Button {} label: { Text(title); Text(about) } }
    /// Something here can clean up
    private var cleans: Bool { ai.here || ai.hasKey }

    // MARK: Picture

    @ViewBuilder private var stage: some View {
        if tool == .clean {
            EditorStage(session: session, playing: false, focusing: false, marking: cleans, ratio: nil, dialing: false)
        } else {
            ZStack {
                if let draft, let flat = session.flat {
                    CropCanvas(style: tool == .extend ? .extend : .reframe, free: ai.hasKey, image: flat, state: draft, size: session.photoSize,
                               ratio: nil, dialing: false, onEditing: { touching = $0 },
                               onCrop: { f in var s = draft; s.setCropFrame(f, session.photoSize); self.draft = s },
                               onDraft: { self.draft = $0 })
                        .padding(.horizontal, tool == .reframe ? 32 : 0)
                } else if let img = session.preview {
                    Image(uiImage: img).resizable().scaledToFit().padding(.horizontal, 32).accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(!session.cleaning)
            .overlay { if session.cleaning { Rectangle().fill(.black.opacity(0.35)).allowsHitTesting(false) } }
            .clipped()
        }
    }

    // MARK: Below

    @ViewBuilder private var footer: some View {
        if session.cleaning {
            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    LoadingIndicator(diameter: 20).tint(.primary)
                    Text(tool == .extend ? "Extending…" : tool == .reframe ? "Reframing…" : wish.isEmpty ? "Cleaning Up…" : "Editing…")
                }
                .font(.system(size: 15)).foregroundStyle(.secondary)
                Button("Cancel") { work?.cancel(); session.stopCleaning() }.buttonStyle(.glass).controlSize(.large).accessibilityIdentifier("editor.clean.cancel")
                if tool != .clean || !ai.here { small("This can take a minute.") }
            }
            .padding(.top, 18)
        } else if tool == .clean ? !cleans : tool == .extend && !ai.hasKey {
            VStack(spacing: 12) {
                hint(tool == .extend ? "Add more to the edges of your photos." : "Remove things from your photos, or describe a change.")
                Button("Set Up AI Editing") { settings = true }.buttonStyle(.glass).controlSize(.large).accessibilityIdentifier("editor.clean.setup")
                small("Works with your own key or your own AI server.")
                if tool == .clean { apple }
            }
            .padding(.top, 18)
        } else {
            VStack(spacing: 12) {
                if describing { field }
                else if !touching { hint(advice) }
                if tool == .clean ? !session.marks.isEmpty || !wish.isEmpty : moved && !touching { goButton }
                if let sent { small(sent) }
                // the model on this iPhone knows no words, Apple's does
                if tool == .clean, ai.here, session.marks.isEmpty, !session.cleaning { apple }
            }
            .padding(.top, 18).padding(.bottom, 12)
            .animation(.easeInOut(duration: 0.2), value: moved)
            .animation(.easeInOut(duration: 0.2), value: session.marks.isEmpty)
        }
    }

    private var apple: some View {
        PlaygroundButton(photo: session.preview) { error in
            if let error { Haptics.error(); failure = AIFailure(kind: .other, text: error.localizedDescription) }
            else { Haptics.success(); playground = true }
        }
    }

    private var advice: String {
        switch tool {
        case .clean: session.marks.isEmpty ? (session.shownSuggestions.isEmpty ? "Tap, brush or circle what you want to remove. Pinch to pan and zoom." : "Tap what is highlighted, or brush over anything else.") : "Keep brushing to remove additional objects."
        case .extend: moved ? "" : "Drag the edges outwards."
        case .reframe: moved ? "" : "Touch and drag to adjust the perspective. Use two fingers to pan, zoom or rotate."
        }
    }
    /// What leaves the iPhone, and to whom
    private var sent: String? {
        let who = ai.who
        switch tool {
        case .clean:
            if ai.here { return session.marks.isEmpty || !session.asset.isLivePhoto ? nil : "The Live Photo is saved as a still photo." }
            if session.marks.isEmpty { return wish.isEmpty ? nil : "The whole photo is sent to \(who)." }
            return "The part you mark and what is around it are sent to \(who)." + (session.asset.isLivePhoto ? " The Live Photo is saved as a still photo." : "")
        case .extend, .reframe:
            guard let draft, moved, !touching, draft.cropSpace(session.photoSize).beyond(draft.cropFrame(session.photoSize)).contains(where: { $0 > 0.5 }) else { return nil }
            return "The photo is sent to \(who) to fill in the edges." + (session.asset.isLivePhoto ? " The Live Photo is saved as a still photo." : "")
        }
    }

    private var goButton: some View {
        Button { start() } label: {
            Text(tool == .clean && !wish.isEmpty ? "Apply" : tool.title).font(.system(size: 17, weight: .semibold)).foregroundStyle(.black)
                .padding(.horizontal, 12)
        }
        .buttonStyle(.glassProminent).buttonBorderShape(.capsule).controlSize(.large).tint(.yellow)
        .accessibilityIdentifier("editor.clean.go").transition(.opacity)
    }

    private var field: some View {
        TextField(session.marks.isEmpty ? "Describe a change" : "Say what should be there", text: $text, axis: .vertical)
            .lineLimit(1...3).focused($typing).submitLabel(.done)
            .onChange(of: text) { _, t in if t.contains("\n") { text = t.replacingOccurrences(of: "\n", with: " "); typing = false } }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 24))
            .padding(.horizontal, 16)
            .accessibilityIdentifier("editor.clean.text")
    }
    private func hint(_ s: String) -> some View {
        Text(s).font(.system(size: 15)).foregroundStyle(.secondary).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 40)
    }
    private func small(_ s: String) -> some View {
        Text(s).font(.system(size: 12)).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal, 24)
    }

    private func start() {
        typing = false
        Haptics.light()
        let wish = wish
        work = Task {
            do {
                if tool == .clean { try await session.clean(wish, here: ai.here); text = ""; describing = false }
                else if let draft { try await session.extend(draft); close() }
                Haptics.success()
            } catch {
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled { return }
                Haptics.error()
                failure = error as? AIFailure ?? AIFailure(kind: .other, text: error.localizedDescription)
            }
        }
    }
}

/// The editor's way back to the photo in the viewer.
struct EditorHome {
    /// Where a photo of this shape (width / height) lies in the viewer, in the window
    var rect: (CGFloat) -> CGRect? = { _ in nil }
    /// The photo flies back: the viewer's bars may come
    var leaving: () -> Void = {}
    /// It has arrived
    var left: () -> Void = {}
}
private struct EditorHomeKey: EnvironmentKey { static let defaultValue = EditorHome() }
extension EnvironmentValues {
    var editorHome: EditorHome {
        get { self[EditorHomeKey.self] }
        set { self[EditorHomeKey.self] = newValue }
    }
}
