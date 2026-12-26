import SwiftUI

/// The folders in Drime, one level at a time
@MainActor
enum DrimeFolders {
    #if DEBUG && targetEnvironment(simulator)
    /// Made-up folders for the walkthrough, without an account
    static let isSample = ProcessInfo.processInfo.environment["HR_FOLDERS_SAMPLE"] != nil
    private static let sample: [(id: Int64, parent: Int64?, name: String)] = [
        (1, nil, LocationRules.standard), (2, 1, "iPhone"), (3, 1, "Old Phone"), (4, nil, "Family Photos"), (5, 4, "2025"), (6, 4, "2026"), (7, 6, "09"), (8, nil, "Documents"), (20, nil, LocationRules.standard)]
    private static let family = DrimeWorkspace(id: 9, name: "Family")
    #else
    static let isSample = false
    #endif

    /// Without what can't hold a backup: the app's own folder (copies in shared albums lie in there) and folders of other people.
    static func inside(_ dir: DrimeEntry?, of space: DrimeWorkspace?) async throws -> [DrimeEntry] {
        #if DEBUG && targetEnvironment(simulator)
        if isSample {
            return sample.filter { $0.parent == dir?.id && ($0.id == 20) == (space != nil) }.map {
                DrimeEntry(id: $0.id, name: $0.name, type: "folder", hash: "", parentId: $0.parent, fileSize: nil, fileHash: nil, mime: nil,
                           capturedAt: nil, clientLastModified: nil, createdAt: nil, thumbnailURL: nil)
            }
        }
        #endif
        let api = DrimeAPI.shared
        var l = try await api.children(of: dir, type: "folder", workspace: space?.id ?? 0).filter(\.isFolder)
        if dir == nil, space == nil {
            var not = Set(try await api.foldersSharedWithMe().map(\.entry.id))
            if let own = try await api.appFolder(create: false) { not.insert(own.id) }
            l.removeAll { not.contains($0.id) }
        }
        return l.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func workspaces() async throws -> [DrimeWorkspace] {
        #if DEBUG && targetEnvironment(simulator)
        if isSample { return [family] }
        #endif
        return try await DrimeAPI.shared.myWorkspaces()
    }

    /// What Drime's own app uses in this workspace: "Camera uploads" and in it this device's folder, made if there is none.
    static func standard(_ space: DrimeWorkspace?) async throws -> (choice: LocationRules.Choice, sorted: Bool) {
        let api = DrimeAPI.shared, id = space?.id ?? 0
        let root = try await api.folder(named: LocationRules.standard, in: nil, workspace: id)
        let name = LocationRules.device(try await api.children(of: root, type: "folder").map(\.name), otherwise: DrimeLayout.defaultDeviceName)
        let own = try await api.folder(named: name, in: root)
        let sorted = LocationRules.sortedByMonth(try await api.children(of: own, type: "folder").map(\.name))
        return (LocationRules.choice(id: own.id, names: [root.name, own.name], workspace: space.map { ($0.id, $0.name) }), sorted)
    }
}

/// Chooses the backup folder: the workspace, then folder after folder, or a typed path. The start is the personal workspace.
struct FolderPicker: View {
    @Environment(\.dismiss) private var dismiss
    @State private var place = BackupPlace.shared
    @State private var way: [DrimeEntry] = []
    @State private var typing = false
    @State private var busy = false
    @State private var error: String?
    @State private var missing: Missing?
    @State private var space: DrimeWorkspace?
    @State private var spaces: [DrimeWorkspace] = []
    @State private var maySee = DrimeAPI.shared.mayReadWorkspaces || DrimeFolders.isSample
    /// A folder in a workspace waits for the OK
    @State private var ask: Pick?

    private struct Pick { let choice: LocationRules.Choice; let sorted: Bool }

    /// A typed path that is not there from some point on
    private struct Missing { let found: [DrimeEntry]; let names: [String] }

    var body: some View {
        NavigationStack(path: $way) {
            level([])
                .navigationDestination(for: DrimeEntry.self) { e in
                    level(Array(way.prefix { $0.id != e.id }) + [e])
                }
        }
        .sheet(isPresented: $typing) {
            TextPrompt(title: "Go to Folder", placeholder: "Photos/My Backup", text: "") { s in Task { await go(s) } }
                .presentationDetents([.medium])
        }
        .alert("Create This Folder?", isPresented: Binding(get: { missing != nil }, set: { if !$0 { missing = nil } }), presenting: missing) { m in
            Button("Create") { Task { await make(m) } }
            Button("Cancel", role: .cancel) {}
        } message: { m in Text("“\((m.found.map(\.name) + m.names).joined(separator: "/"))” is not in your Drime yet.") }
        .alert("Couldn’t Open the Folder", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
        .alert("Back Up to “\(space?.name ?? "")”?", isPresented: Binding(get: { ask != nil }, set: { if !$0 { ask = nil } }), presenting: ask) { p in
            Button("Back Up Here") { take(p) }.accessibilityIdentifier("folders.workspace.ok")
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Other members of this workspace can see the photos backed up here, hidden ones too, and may be able to delete them. If you leave the workspace, you lose access to them.")
        }
        .disabled(busy)
        .task { await loadSpaces() }
    }

    private func loadSpaces() async {
        guard maySee else { return }
        do {
            spaces = try await DrimeFolders.workspaces()
            if let w = place.chosen?.workspace, way.isEmpty { space = spaces.first { $0.id == w } }
        } catch { if !Task.isCancelled { self.error = String(localized: "Your workspaces could not be loaded. The folders of your personal space are here.") } }
    }

    /// Signing in again to the same account changes nothing else.
    private func allowSpaces() async {
        busy = true; defer { busy = false }
        do {
            _ = try await DrimeConnection.shared.signIn()
            maySee = DrimeAPI.shared.mayReadWorkspaces
            if maySee { await loadSpaces() } else { error = String(localized: "Drime didn’t let the app see your workspaces. Your backup goes on as before.") }
        } catch DrimeSignIn.Failure.cancelled {
        } catch { self.error = error.localizedDescription }
    }

    private func use(_ c: LocationRules.Choice, sorted: Bool) {
        let p = Pick(choice: c, sorted: sorted)
        if space == nil { take(p) } else { ask = p }
    }
    private func take(_ p: Pick) {
        place.choose(p.choice, sorted: p.sorted)
        Haptics.success()
        dismiss()
    }
    private func useStandard() async {
        busy = true; defer { busy = false }
        do { let s = try await DrimeFolders.standard(space); use(s.choice, sorted: s.sorted) } catch { self.error = error.localizedDescription }
    }

    @ViewBuilder private var top: some View {
        if !maySee {
            Section {
                Button("Choose a Workspace…") { Task { await allowSpaces() } }.accessibilityIdentifier("folders.workspaces.allow")
            } footer: { Text("For this you sign in to Drime once more and allow the app to see your workspaces. Your backup stays as it is.") }
        } else if !spaces.isEmpty {
            Section {
                Picker("Workspace", selection: $space) {
                    Text("Personal").tag(DrimeWorkspace?.none)
                    ForEach(spaces) { Text(verbatim: $0.name).tag(DrimeWorkspace?.some($0)) }
                }
                .accessibilityIdentifier("folders.workspace")
            }
        }
        Section {
            Button { Task { await useStandard() } } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Use Drime’s Default").foregroundStyle(Color.primary)
                    Text("Camera uploads, in a folder for this device").font(.footnote).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityIdentifier("folders.standard")
        }
    }

    private func level(_ here: [DrimeEntry]) -> some View {
        FolderLevel(here: here, space: space, top: here.isEmpty ? AnyView(top) : nil, open: { way = here + [$0] }) { c, sorted in use(c, sorted: sorted) }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { Button("Cancel") { dismiss() } }
            if here.isEmpty {
                ToolbarItem(placement: .bottomBar) {
                    Button("Type a Path…") { typing = true }.accessibilityIdentifier("folders.type")
                }
            }
        }
    }

    private func go(_ text: String) async {
        guard let names = LocationRules.typed(text) else { error = String(localized: "Type the names of the folders with a slash between them."); return }
        busy = true; defer { busy = false }
        do {
            var found: [DrimeEntry] = []
            for (n, name) in names.enumerated() {
                let l = try await DrimeFolders.inside(found.last, of: space)
                guard let i = LocationRules.match(name, in: l.map(\.name)) else {
                    // (the app's own folder and those of others are there, but no place for a backup)
                    if n == 0, space == nil, try await DrimeAPI.shared.children(of: nil, type: "folder", query: name).contains(where: { $0.name == name }) {
                        error = String(localized: "This folder can’t be used for the backup."); return
                    }
                    missing = Missing(found: found, names: Array(names.dropFirst(n))); return
                }
                found.append(l[i])
            }
            way = found
        } catch { self.error = error.localizedDescription }
    }

    private func make(_ m: Missing) async {
        busy = true; defer { busy = false }
        do {
            var all = m.found
            for n in m.names { all.append(try await DrimeAPI.shared.createFolder(n, in: all.last, workspace: space?.id ?? 0)) }
            way = all
        } catch { self.error = error.localizedDescription }
    }
}

/// One folder: what is in it, and below the button that takes it
private struct FolderLevel: View {
    let here: [DrimeEntry]
    let space: DrimeWorkspace?
    /// Above the folders of the first level
    let top: AnyView?
    let open: (DrimeEntry) -> Void
    /// true: it has month folders
    let use: (LocationRules.Choice, Bool) -> Void
    @State private var place = BackupPlace.shared
    @State private var folders: [DrimeEntry]?
    @State private var error: String?
    @State private var naming = false
    @State private var tries = 0
    private struct Load: Hashable { let tries: Int; let space: Int64? }

    private var choice: LocationRules.Choice { LocationRules.choice(id: here.last?.id ?? 0, names: here.map(\.name), workspace: space.map { ($0.id, $0.name) }) }

    var body: some View {
        List {
            top
            Section {
                ForEach(folders ?? []) { f in
                    Button { open(f) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "folder.fill").foregroundStyle(.tint)
                            Text(verbatim: f.name).foregroundStyle(Color.primary)
                            Spacer(minLength: 8)
                            if used(f) { Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityLabel("Current backup folder") }
                            Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                    }
                    .accessibilityIdentifier("folder.\(f.name)")
                }
                if folders == nil, error == nil { HStack { Spacer(); ProgressView(); Spacer() } }
                if let error {
                    Text(error).foregroundStyle(.secondary)
                    Button("Try Again") { tries += 1 }
                }
                if folders?.isEmpty == true { Text("No Folders").foregroundStyle(.secondary) }
            } footer: { Text(verbatim: L(hint)) }
        }
        .navigationTitle(here.last?.name ?? "Drime")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !here.isEmpty, !DrimeFolders.isSample {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("New Folder", systemImage: "folder.badge.plus") { naming = true }.accessibilityIdentifier("folders.new")
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if choice != .nowhere {
                Button { use(choice, LocationRules.sortedByMonth((folders ?? []).map(\.name))) } label: {
                    Text("Back Up to This Folder").font(.headline).frame(maxWidth: .infinity, minHeight: 50)
                }
                .buttonStyle(.glassProminent)
                .disabled(folders == nil)
                .padding(.horizontal, 28).padding(.bottom, 8)
                .accessibilityIdentifier("folders.use")
            }
        }
        .sheet(isPresented: $naming) {
            TextPrompt(title: "New Folder", placeholder: "Name", text: "") { s in Task { await make(s) } }.presentationDetents([.medium])
        }
        .onChange(of: space) { folders = nil }
        .task(id: Load(tries: tries, space: space?.id)) {
            error = nil
            do { folders = try await DrimeFolders.inside(here.last, of: space) }
            catch is CancellationError {}
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    private var hint: String {
        switch choice {
        case .nowhere: here.isEmpty ? "Open the folder your backup should go to." : "Each device has its own folder in here. Open one, or make a new one."
        default: "New photos go here. Photos and videos already in this folder and the folders in it appear in your library. Nothing is moved."
        }
    }

    private func used(_ f: DrimeEntry) -> Bool {
        guard place.workspace == space?.id ?? 0 else { return false }
        let path = (here + [f]).map(\.name).joined(separator: "/")
        return place.path == path || place.path.hasPrefix(path + "/")
    }

    private func make(_ text: String) async {
        guard let n = LocationRules.typed(text)?.joined(separator: "-") else { return }
        do {
            // a folder with this name that is there already is opened
            open(try await DrimeAPI.shared.folder(named: n, in: here.last))
            tries += 1
        } catch { self.error = error.localizedDescription }
    }
}

/// Where the backup goes and how it is sorted, in Backup
struct BackupFolderSection: View {
    @State private var place = BackupPlace.shared
    @State private var choosing = false

    var body: some View {
        Section {
            Button { choosing = true } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Backup Folder").foregroundStyle(Color.primary)
                    Text(verbatim: place.title).font(.footnote).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityIdentifier("backup.folder")
            // on the button, never on the Section: in a List that runs once per row, and nothing opens
            .sheet(isPresented: $choosing) { FolderPicker() }
            Picker(selection: Binding(get: { place.folders }, set: { place.sort($0) })) {
                Text("By Album").tag(BackupFolders.album)
                Text("By Month").tag(BackupFolders.month)
                Text("No Folders").tag(BackupFolders.none)
            } label: { InfoLabel(title: "Sort into Folders", topic: .backupFolder) }
            .accessibilityIdentifier("backup.sort")
        }
    }
}
