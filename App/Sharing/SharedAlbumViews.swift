import SwiftUI

/// What the album screen can show for an album shared through Drime, or for an iCloud one that can be synced there.
enum SharedAlbumStep: Identifiable, Equatable {
    case add, people, rename, stop, delete, leave, sync, unsync
    case remove([String])
    var id: String {
        switch self {
        case .add: "add"; case .people: "people"; case .rename: "rename"; case .stop: "stop"
        case .delete: "delete"; case .leave: "leave"; case .remove: "remove"
        case .sync: "sync"; case .unsync: "unsync"
        }
    }
    var isSheet: Bool { self == .add || self == .people || self == .rename || self == .sync }
}

/// One change to a shared album with the taps and words that belong to its outcome. true = it worked.
@MainActor
enum SharedAlbumActions {
    @discardableResult
    static func run(_ app: AppModel, busy: String, done: String?, _ work: @MainActor () async throws -> Void) async -> Bool {
        app.busy = busy
        defer { app.busy = nil }
        do {
            try await work()
            Haptics.success()
            if let done { app.toast(done) }
            return true
        } catch {
            Haptics.error()
            app.toast(SharingError.text(error))
            return false
        }
    }

    static func add(_ ids: [String], to album: String, app: AppModel) async {
        guard !ids.isEmpty else { return }
        let total = ids.count
        app.busy = String(localized: "Adding …")
        let r = await SharedAlbums.shared.add(ids, to: album) { n in
            if total > 1 { app.busy = String(localized: "Adding \(n + 1) of \(total) …") }
        }
        app.busy = nil
        let missed = r.notBackedUp + r.failed
        if missed == 0 {
            Haptics.success()
            app.toast(r.done == 1 ? String(localized: "1 item added") : String(localized: "\(r.done) items added"))
            return
        }
        if r.done > 0 { Haptics.warning() } else { Haptics.error() }
        var text = String(localized: "\(r.done) of \(total) added.")
        if r.notBackedUp > 0 { text += " " + String(localized: "\(r.notBackedUp) could not be backed up to Drime first.") }
        if let why = r.reason { text += " " + why }
        app.toast(text)
    }
}

// MARK: - Hooks for the album screen

/// Entries for the album's "…" menu; nothing for other albums.
struct SharedAlbumMenu: View {
    let id: String
    @Binding var step: SharedAlbumStep?

    var body: some View {
        if let a = SharedAlbums.shared.album(id) {
            Button(a.mine ? String(localized: "Manage People") : String(localized: "People"), systemImage: "person.2") { step = .people }
            if SharedAlbums.shared.canAdd(id) {
                Button(String(localized: "Fotos hinzufügen"), systemImage: "plus") { step = .add }
            }
            if a.mine {
                Button(String(localized: "Rename Shared Album"), systemImage: "pencil") { step = .rename }
                if !a.people.isEmpty || a.peopleKnown != true {
                    Button(String(localized: "Stop Sharing"), systemImage: "person.2.slash", role: .destructive) { step = .stop }
                }
                Button(String(localized: "Delete Shared Album"), systemImage: "trash", role: .destructive) { step = .delete }
            } else {
                Button(String(localized: "Leave Shared Album"), systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) { step = .leave }
            }
            Divider()
        } else if AlbumSync.shared.offers(id) {
            // an album made in Apple's Photos
            if AlbumSync.shared.complete(id) {
                Button(String(localized: "Unsync"), systemImage: "icloud.slash", role: .destructive) { step = .unsync }
            } else {
                Button(String(localized: "Sync to Drime"), systemImage: "icloud.and.arrow.up") { step = .sync }
                    .accessibilityIdentifier("album.sync")
            }
            Divider()
        }
    }
}

/// "Remove from Shared Album", where that is possible.
struct SharedAlbumRemoveButton: View {
    let id: String
    let items: [String]
    @Binding var step: SharedAlbumStep?

    var body: some View {
        let mine = SharedAlbums.shared.removable(items, from: id)
        if !mine.isEmpty, mine.count == items.count {
            Button(String(localized: "Remove from Shared Album"), systemImage: "rectangle.stack.badge.minus", role: .destructive) {
                step = .remove(mine)
            }
        }
    }
}

extension View {
    /// Sheets and questions for an album shared through Drime. `gone`: the album was deleted or left.
    func sharedAlbumSteps(_ id: String, step: Binding<SharedAlbumStep?>, gone: @escaping () -> Void) -> some View {
        modifier(SharedAlbumSteps(id: id, step: step, gone: gone))
    }
    /// Touch and hold on a shared album: people, add, rename, delete (or leave).
    func sharedAlbumContextMenu(_ id: String) -> some View { modifier(SharedAlbumHold(id: id)) }
}

private struct SharedAlbumHold: ViewModifier {
    let id: String
    @State private var step: SharedAlbumStep?

    func body(content: Content) -> some View {
        // an album from iCloud can't be changed by apps: only synced to Drime
        if SharedAlbums.shared.album(id) != nil || AlbumSync.shared.offers(id) || step != nil {
            content.contextMenu { SharedAlbumMenu(id: id, step: $step) }
                .modifier(SharedAlbumSteps(id: id, step: $step, refreshes: false, gone: {}))
        } else { content }
    }
}

private struct SharedAlbumSteps: ViewModifier {
    let id: String
    @Binding var step: SharedAlbumStep?
    var refreshes = true
    let gone: () -> Void
    @Environment(AppModel.self) private var app

    private var name: String { SharedAlbums.shared.album(id)?.name ?? PhotoIndex.shared.sharedAlbum(id)?.title ?? "" }
    private var sheet: Binding<SharedAlbumStep?> {
        Binding(get: { step?.isSheet == true ? step : nil }, set: { step = $0 })
    }
    private var asking: Binding<Bool> {
        Binding(get: { step?.isSheet == false }, set: { if !$0 { step = nil } })
    }

    func body(content: Content) -> some View {
        content
            .task { if refreshes, SharedAlbums.shared.album(id) != nil { await SharedAlbums.shared.refresh() } }
            .sheet(item: sheet) { s in sheetContent(s) }
            .alert(title, isPresented: asking, presenting: step) { s in
                Button(String(localized: "Abbrechen"), role: .cancel) {}
                Button(verb(s), role: .destructive) { Task { await perform(s) } }
            } message: { s in Text(message(s)) }
    }

    @ViewBuilder private func sheetContent(_ s: SharedAlbumStep) -> some View {
        switch s {
        case .add:
            PhotoPicker(exclude: []) { ids in Task { await SharedAlbumActions.add(ids, to: id, app: app) } }
        case .rename:
            TextPrompt(title: String(localized: "Rename Shared Album"), placeholder: String(localized: "Albumname"), text: name) { n in
                Task {
                    await SharedAlbumActions.run(app, busy: String(localized: "Renaming …"), done: nil) {
                        try await SharedAlbums.shared.rename(id, to: n)
                    }
                }
            }
        case .sync: AlbumSyncPage(id: id)
        default:
            NavigationStack { SharedPeopleView(id: id) }
        }
    }

    private var title: String {
        switch step {
        case .stop: String(localized: "Stop sharing “\(name)”?")
        case .delete: String(localized: "Delete “\(name)”?")
        case .leave: String(localized: "Leave “\(name)”?")
        case .unsync: String(localized: "Unsync “\(name)”?")
        case .remove(let ids): ids.count == 1 ? String(localized: "Remove this item?") : String(localized: "Remove \(ids.count) items?")
        default: ""
        }
    }

    private func verb(_ s: SharedAlbumStep) -> String {
        switch s {
        case .stop: String(localized: "Stop Sharing")
        case .delete: String(localized: "Delete Shared Album")
        case .leave: String(localized: "Leave")
        case .unsync: String(localized: "Unsync")
        default: String(localized: "Remove")
        }
    }

    private func message(_ s: SharedAlbumStep) -> String {
        switch s {
        case .stop: String(localized: "Nobody else can open it any more. The album stays in your Drime.")
        case .delete: String(localized: "The album moves to your Drime trash for everyone, with everything other people added. Your library and its backup are not changed.")
        case .leave: String(localized: "You can’t open it again until you are invited again. Photos you saved to your library stay.")
        case .unsync:
            AlbumSync.shared.icloud(id) == nil
                ? String(localized: "The album is gone from iCloud, so these are your last copies. They move to your Drime trash.")
                : String(localized: "The copies move to your Drime trash and new photos are no longer synced. The shared album is not changed.")
        default: String(localized: "It disappears for everyone in this album. Your library and its backup are not changed.")
        }
    }

    private func perform(_ s: SharedAlbumStep) async {
        let shared = SharedAlbums.shared
        switch s {
        case .stop:
            await SharedAlbumActions.run(app, busy: String(localized: "Stopping …"), done: String(localized: "Sharing stopped")) {
                try await shared.stopSharing(id)
            }
        case .delete:
            if await SharedAlbumActions.run(app, busy: String(localized: "Deleting …"), done: String(localized: "Shared album deleted"), {
                try await shared.delete(id)
            }) { gone() }
        case .leave:
            if await SharedAlbumActions.run(app, busy: String(localized: "Leaving …"), done: String(localized: "You left the album"), {
                try await shared.leave(id)
            }) { gone() }
        case .unsync:
            let last = AlbumSync.shared.icloud(id) == nil
            AlbumSync.shared.unsync(id)
            Haptics.success()
            if last { gone() }
        case .remove(let ids):
            app.endSelection()
            await SharedAlbumActions.run(app, busy: String(localized: "Removing …"), done: nil) {
                try await shared.remove(ids, from: id)
            }
        default: break
        }
    }
}

// MARK: - New album

/// The "New Shared Album" tile at the end of the Shared Albums row (only with Drime connected).
struct NewSharedAlbumCard: View {
    @Environment(\.cardSide) private var side
    @State private var creating = false

    var body: some View {
        if DrimeAPI.shared.isConnected {
            Button { creating = true } label: {
                RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.appFill)
                    .frame(width: side, height: side)
                    .overlay { Image(systemName: "person.2.badge.plus").font(.system(size: 28, weight: .medium)).foregroundStyle(.blue) }
                    .overlay(alignment: .bottomLeading) {
                        Text(String(localized: "New Shared Album")).font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary).multilineTextAlignment(.leading).padding(10)
                    }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("sharedAlbum.new")
            .sheet(isPresented: $creating) { NewSharedAlbumSheet() }
        }
    }
}

/// Name first, then the people: nobody is invited without the confirmation on the second page.
struct NewSharedAlbumSheet: View {
    /// photos that go into it at once
    var initial: [String] = []
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    @State private var name = ""
    @State private var working = false
    @State private var problem: String?
    @State private var created: String?
    @FocusState private var focused: Bool

    private var trimmed: String { name.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        // two pages of their own: nothing of the first one's bar stays on the second
        if let created { NavigationStack { SharedPeopleView(id: created) } } else { NavigationStack { form } }
    }

    private var form: some View {
        Form {
            Section {
                TextField(String(localized: "Albumname"), text: $name)
                    .focused($focused)
                    .submitLabel(.done)
                    .onSubmit(create)
            } footer: {
                Text(String(localized: "The album is a folder in your Drime. Photos you add are copied there from your backup and use your Drime storage. You choose who can see it next."))
            }
            if let problem { Section { Text(problem).foregroundStyle(.red) } }
        }
        .navigationTitle(String(localized: "New Shared Album"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { Button(String(localized: "Abbrechen")) { dismiss() } }
            ToolbarItem(placement: .topBarTrailing) {
                if working { ProgressView() } else {
                    Button(String(localized: "Erstellen"), action: create).bold().disabled(trimmed.isEmpty)
                }
            }
        }
        .task { try? await Task.sleep(for: .milliseconds(350)); focused = true }
    }

    private func create() {
        guard !trimmed.isEmpty, !working else { return }
        working = true; problem = nil
        Task {
            do {
                let id = try await SharedAlbums.shared.create(trimmed)
                Haptics.success()
                created = id
                if !initial.isEmpty {
                    let app = self.app, ids = initial
                    Task { await SharedAlbumActions.add(ids, to: id, app: app) }
                }
            } catch {
                Haptics.error()
                problem = SharingError.text(error)
            }
            working = false
        }
    }
}

// MARK: - People

/// Who can see an album. The owner invites, changes and removes people; members only see the list.
struct SharedPeopleView: View {
    let id: String
    /// Pushed inside a sheet that has its own "Done"
    var embedded = false
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var canEdit = false
    @State private var confirmInvite = false
    @State private var removing: SharedAlbums.Person?
    @State private var working = false
    @State private var message: String?
    @State private var step: SharedAlbumStep?

    var body: some View {
        let album = SharedAlbums.shared.album(id)
        List {
            if let album {
                peopleSection(album)
                if album.mine { inviteSection }
                Section {
                    Button(album.mine ? String(localized: "Delete Shared Album") : String(localized: "Leave Shared Album"), role: .destructive) {
                        step = album.mine ? .delete : .leave
                    }
                    .accessibilityIdentifier("sharedAlbum.delete")
                }
            } else {
                Text(SharingError.unknownAlbum.localizedDescription).foregroundStyle(.secondary)
            }
        }
        .navigationTitle(album?.name ?? String(localized: "People"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { if !embedded { ToolbarItem(placement: .topBarTrailing) { Button(String(localized: "Fertig")) { dismiss() }.bold() } } }
        .disabled(working)
        .modifier(SharedAlbumSteps(id: id, step: $step, refreshes: false, gone: { dismiss() }))
        .alert(String(localized: "Send this invitation?"), isPresented: $confirmInvite) {
            Button(String(localized: "Abbrechen"), role: .cancel) {}
            Button(String(localized: "Invite")) { invite() }
        } message: { Text(inviteText(album?.name ?? "")) }
        .alert(String(localized: "Remove this person?"), isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { p in
            Button(String(localized: "Abbrechen"), role: .cancel) {}
            Button(String(localized: "Remove"), role: .destructive) { change { try await SharedAlbums.shared.removePerson(p, from: id) } }
        } message: { p in Text(String(localized: "\(p.name ?? p.email) can’t open this album any more. Photos they saved stay with them.")) }
    }

    // MARK: List

    private func peopleSection(_ a: SharedAlbums.Album) -> some View {
        Section {
            LabeledContent(a.mine ? String(localized: "You") : (a.owner ?? String(localized: "Another Drime account")), value: String(localized: "Owner"))
            ForEach(a.people) { p in
                if a.mine { managedRow(p) } else { row(p) }
            }
        } header: { Text(String(localized: "People")) } footer: {
            if a.peopleKnown != true { Text(String(localized: "Drime didn’t say who else has access.")) }
            else if a.people.isEmpty, a.mine { Text(String(localized: "Nobody else can see this album yet.")) }
        }
    }

    private func permission(_ p: SharedAlbums.Person) -> String {
        switch p.canEdit {
        case true?: String(localized: "Can add")
        case false?: String(localized: "Can view")
        case nil: "–"
        }
    }

    private func row(_ p: SharedAlbums.Person) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(p.name ?? p.email).foregroundStyle(.primary)
                if p.name != nil, p.name != p.email, !p.email.isEmpty { Text(p.email).font(.footnote).foregroundStyle(.secondary) }
            }
            Spacer()
            Text(permission(p)).foregroundStyle(.secondary)
        }
    }

    private func managedRow(_ p: SharedAlbums.Person) -> some View {
        Menu {
            Button(String(localized: "Can view"), systemImage: p.canEdit == false ? "checkmark" : "eye") { set(p, false) }
            Button(String(localized: "Can add and remove photos"), systemImage: p.canEdit == true ? "checkmark" : "plus") { set(p, true) }
            Divider()
            Button(String(localized: "Remove"), systemImage: "person.badge.minus", role: .destructive) { removing = p }
        } label: { row(p).contentShape(.rect) }
    }

    // MARK: Inviting

    private var inviteSection: some View {
        Section {
            TextField(String(localized: "E-mail address"), text: $address)
                .keyboardType(.emailAddress)
                .textContentType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Picker(String(localized: "Permission"), selection: $canEdit) {
                Text(String(localized: "Can view")).tag(false)
                Text(String(localized: "Can add and remove photos")).tag(true)
            }
            Button {
                if SharedText.email(address) == nil { message = SharingError.noAddress.localizedDescription; Haptics.error() }
                else { message = nil; confirmInvite = true }
            } label: {
                HStack { Text(String(localized: "Invite …")); Spacer(); if working { ProgressView() } }
            }
            .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty)
            if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
        } header: { Text(String(localized: "Invite")) } footer: {
            Text(String(localized: "Use the address of their Drime account. People get the full-size files, including where a photo was taken."))
        }
    }

    private func inviteText(_ album: String) -> String {
        let who = SharedText.email(address) ?? address
        return canEdit ? String(localized: "\(who) will be able to view, save, add and remove photos in “\(album)”.")
                       : String(localized: "\(who) will be able to view and save the photos in “\(album)”.")
    }

    private func invite() {
        let to = address, edit = canEdit
        change {
            let listed = try await SharedAlbums.shared.invite(to, canEdit: edit, to: id)
            address = ""
            message = listed ? nil : String(localized: "Drime accepted the invitation but doesn’t list this person yet. Check that the address belongs to a Drime account.")
        }
    }

    private func set(_ p: SharedAlbums.Person, _ edit: Bool) {
        guard p.canEdit != edit else { return }
        change { try await SharedAlbums.shared.setPermission(p, canEdit: edit, in: id) }
    }

    private func change(_ work: @escaping @MainActor () async throws -> Void) {
        working = true; message = nil
        Task {
            do { try await work(); Haptics.success() } catch { Haptics.error(); message = SharingError.text(error) }
            working = false
        }
    }
}
