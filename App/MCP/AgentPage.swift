import SwiftUI

/// The way into everything with AI, with the number of proposals that wait.
struct AgentRow: View {
    var body: some View {
        let n = AgentCenter.inUse ? AgentCenter.shared.requests.count : 0
        // (`.badge` stands behind the arrow here)
        NavigationLink { AgentPage() } label: { LabeledContent("AI") { if n > 0 { Text(n.formatted()) } } }
            .accessibilityIdentifier("account.agents")
    }
}

/// Everything with AI on one page: assistants (Claude and others that speak MCP) and editing photos with an own key.
/// Dialogs and tasks hang on the list, never on a `Section`.
struct AgentPage: View {
    @State private var agents = AgentCenter.shared
    @State private var ai = AIEditor.shared

    var body: some View {
        List {
            if !agents.requests.isEmpty { waiting }
            assistants
            editing
        }
        .navigationTitle("AI")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var waiting: some View {
        Section {
            ForEach(agents.requests) { r in
                NavigationLink { AgentRequestPage(request: r) } label: { AgentRequestRow(request: r) }
            }
        } header: { Text("Waiting for You") } footer: {
            Text("Nothing is removed until you confirm it.")
        }
    }

    private var assistants: some View {
        Section {
            NavigationLink { AgentLocalPage() } label: { way("On This iPhone", .onThisPhone, agents.serverWanted) }
                .accessibilityIdentifier("agents.local")
            NavigationLink { AgentWorkerPage() } label: {
                way("Your Own Cloudflare", .ownServer, agents.link != nil,
                    detail: agents.serverSignedOut ? "Drime has ended its access. Tap to allow it again." : nil)
            }
            .accessibilityIdentifier("agents.own")
            NavigationLink("What They May Do") { AgentRightsPage() }
                .accessibilityIdentifier("agents.rights")
            NavigationLink("Activity") { AgentActivityPage() }
                .accessibilityIdentifier("agents.activity")
        } header: {
            HStack(spacing: 2) { Text("AI Assistants"); InfoButton(topic: .assistants) }.textCase(nil)
        } footer: {
            Text("What an assistant reads goes to the company that runs it.")
        }
    }

    private var editing: some View {
        Section {
            NavigationLink { AIEditingPage() } label: { LabeledContent("Service", value: ai.hasKey ? ai.service.title : ai.service == .custom ? "Not Set Up" : "No Key") }
                .accessibilityIdentifier("account.ai")
        } header: {
            HStack(spacing: 2) { Text("Photo Editing"); InfoButton(topic: .photoEditing) }.textCase(nil)
        }
    }

    private func way(_ name: String, _ topic: InfoTopic, _ on: Bool, detail: String? = nil) -> some View {
        HStack {
            InfoLabel(title: name, topic: topic, detail: detail)
            Spacer(minLength: 8)
            Text(on ? "On" : "Off").foregroundStyle(.secondary)
        }
    }
}

/// What assistants may see and change, each switch for itself.
struct AgentRightsPage: View {
    @State private var agents = AgentCenter.shared

    var body: some View {
        @Bindable var agents = agents
        List {
            Section {
                InfoToggle(title: "Allow Changes", topic: .allowChanges, id: "agents.allowChanges", isOn: $agents.allowChanges)
            }
            Section {
                InfoToggle(title: "Share People", topic: .sharePeople, id: "agents.sharePeople", isOn: $agents.sharePeople)
                InfoToggle(title: "Share Locations", topic: .shareLocations, id: "agents.shareLocations", isOn: $agents.shareLocations)
                InfoToggle(title: "Share Originals", topic: .shareOriginals, id: "agents.shareOriginals", isOn: $agents.shareOriginals)
            } footer: {
                // must be read before it is switched on: the place goes along
                if agents.shareOriginals, agents.link != nil { Text("Originals contain the place where they were taken.") }
            }
        }
        .navigationTitle("What They May Do")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Text to copy, shortened in the middle.
struct AgentCopyRow: View {
    let title: LocalizedStringKey
    let value: String
    var secret = false
    @State private var copied = false

    var body: some View {
        Button {
            // a key: not to other devices, and gone from the clipboard after a while
            UIPasteboard.general.setItems([["public.utf8-plain-text": value]],
                                          options: secret ? [.localOnly: true, .expirationDate: Date().addingTimeInterval(600)] : [:])
            Haptics.light()
            copied = true
            Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(.primary)
                    Text(verbatim: secret ? String(value.prefix(12)) + "••••••••" : value)
                        .font(.footnote.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Image(systemName: copied ? "checkmark" : "doc.on.doc").foregroundStyle(.tint)
            }
            .contentShape(.rect)
        }
        .accessibilityLabel(Text(title))
        .accessibilityHint(Text("Copies it"))
    }
}

/// Way A: the server in the app.
struct AgentLocalPage: View {
    @State private var agents = AgentCenter.shared
    @State private var address: String?
    @State private var confirmKey = false

    private var url: String { "http://\(address ?? "—"):\(AgentConfig.port)/mcp" }
    private var command: String { "claude mcp add --transport http fotos \(url) --header \"Authorization: Bearer \(agents.serverKey)\"" }

    var body: some View {
        List {
            Section {
                Toggle("Allow Connections", isOn: Binding(get: { agents.serverWanted }, set: { agents.setServer($0); address = AgentServer.wifiAddress() }))
                    .accessibilityIdentifier("agents.server")
                if agents.serverWanted { status }
            } footer: {
                Text("Not encrypted: only use it in a Wi-Fi you trust.")
            }
            if agents.serverWanted {
                setup
                Section {
                    Button("New Key", role: .destructive) { confirmKey = true }
                }
            }
        }
        .navigationTitle("On This iPhone")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Make a new key?", isPresented: $confirmKey, titleVisibility: .visible) {
            Button("New Key", role: .destructive) { agents.newServerKey(); Haptics.success() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Assistants with the old key can no longer connect.") }
        .task(id: agents.serverWanted) {
            // the address changes with the Wi-Fi
            while !Task.isCancelled { address = AgentServer.wifiAddress(); try? await Task.sleep(for: .seconds(5)) }
        }
        // iOS would lock the screen and with it end the server
        .onChange(of: agents.serverWanted, initial: true) { _, on in UIApplication.shared.isIdleTimerDisabled = on }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
    }

    private var status: some View {
        HStack(spacing: 8) {
            Circle().fill(agents.server == .on ? Color.green : Color.orange).frame(width: 9, height: 9)
            statusText.foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("agents.server.status")
    }
    private var statusText: Text {
        switch agents.server {
        case .on: address == nil ? Text("No Wi-Fi") : Text("Ready for connections")
        case .failed(let why): Text(verbatim: why)
        default: Text("Starting …")
        }
    }

    private var setup: some View {
        Section {
            AgentCopyRow(title: "Address", value: url)
            AgentCopyRow(title: "Access Key", value: agents.serverKey, secret: true)
            AgentCopyRow(title: "Command for Claude Code", value: command, secret: true)
        } header: { Text("Set Up on Your Computer") } footer: {
            Text("Treat the key like a password. Keep this page open to stop the iPhone from locking.")
        }
    }
}
