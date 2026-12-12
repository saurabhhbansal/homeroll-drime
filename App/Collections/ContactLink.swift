import SwiftUI
import Contacts
import ContactsUI

/// Person mit einem Kontakt verknüpfen (wie Fotos): Name und Geburtstag kommen aus dem Kontakt.
/// Der Kontakt-Auswahlbogen läuft außerhalb der App – dafür braucht es keine Kontakte-Freigabe.
/// Die Verknüpfung merkt sich die App je Person auf diesem iPhone.
enum ContactLinks {
    private static let key = "contactLinks"
    static func contact(for person: String) -> String? {
        (UserDefaults.standard.dictionary(forKey: key) as? [String: String])?[person]
    }
    static func set(_ contact: String?, for person: String) {
        var d = (UserDefaults.standard.dictionary(forKey: key) as? [String: String]) ?? [:]
        d[person] = contact
        UserDefaults.standard.set(d, forKey: key)
        if contact == nil { setUsesPhoto(false, for: person) }
    }

    /// The contact's photo is the person's picture (instead of their face from a photo), on this iPhone.
    private static let photoKey = "contactLinks.photo"
    static func usesPhoto(_ person: String) -> Bool {
        (UserDefaults.standard.stringArray(forKey: photoKey) ?? []).contains(person)
    }
    static func setUsesPhoto(_ on: Bool, for person: String) {
        var l = Set(UserDefaults.standard.stringArray(forKey: photoKey) ?? [])
        if on { l.insert(person) } else { l.remove(person) }
        UserDefaults.standard.set(Array(l), forKey: photoKey)
    }
}

/// A contact offered while a person's name is typed.
struct ContactMatch: Identifiable, Sendable, Equatable {
    let id: String               // CNContact.identifier
    let name: String
    let birthday: DateComponents?
    let thumbnail: Data?
    let hasPhoto: Bool

    /// "yyyy-MM-dd" like the people's birthDate, when the contact has a full birthday
    var birthDate: String? {
        guard let b = birthday, let y = b.year, let m = b.month, let d = b.day else { return nil }
        return String(format: "%04d-%02d-%02d", y, m, d)
    }
}

/// Searching the contacts by name (needs the Contacts permission, asked when the name field is first used).
enum ContactSearch {
    enum Access: Sendable { case unknown, allowed, denied }

    static var access: Access {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized, .limited: .allowed
        case .notDetermined: .unknown
        default: .denied
        }
    }

    /// Asks once (the system remembers the answer); afterwards only reads the state.
    static func requestAccess() async -> Access {
        guard access == .unknown else { return access }
        _ = try? await CNContactStore().requestAccess(for: .contacts)
        return access
    }

    /// Contacts whose name matches what was typed (any word of it), best first.
    static func find(_ text: String, limit: Int = 8) async -> [ContactMatch] {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, access == .allowed else { return [] }
        return await Task.detached(priority: .userInitiated) { () -> [ContactMatch] in
            let keys: [CNKeyDescriptor] = [CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
                                           CNContactBirthdayKey as CNKeyDescriptor,
                                           CNContactThumbnailImageDataKey as CNKeyDescriptor,
                                           CNContactImageDataAvailableKey as CNKeyDescriptor]
            guard let found = try? CNContactStore().unifiedContacts(matching: CNContact.predicateForContacts(matchingName: q),
                                                                    keysToFetch: keys) else { return [] }
            let folded = SearchText.fold(q)
            let list = found.compactMap { c -> ContactMatch? in
                let name = CNContactFormatter.string(from: c, style: .fullName)
                    ?? [c.givenName, c.familyName].filter { !$0.isEmpty }.joined(separator: " ")
                guard !name.isEmpty else { return nil }
                return ContactMatch(id: c.identifier, name: name, birthday: c.birthday,
                                    thumbnail: c.thumbnailImageData, hasPhoto: c.imageDataAvailable)
            }
            // names starting with what was typed first, then alphabetically
            return list.sorted {
                let a = SearchText.fold($0.name).hasPrefix(folded), b = SearchText.fold($1.name).hasPrefix(folded)
                return a != b ? a : $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            .prefix(limit).map { $0 }
        }.value
    }

    /// The linked contact's photo as a square JPEG for the person's picture (nil without access or photo).
    static func photo(_ contact: String, edge: CGFloat = 320) async -> Data? {
        guard access == .allowed else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> Data? in
            let keys: [CNKeyDescriptor] = [CNContactImageDataKey as CNKeyDescriptor, CNContactThumbnailImageDataKey as CNKeyDescriptor]
            guard let c = try? CNContactStore().unifiedContact(withIdentifier: contact, keysToFetch: keys),
                  let d = c.imageData ?? c.thumbnailImageData, let img = UIImage(data: d) else { return nil }
            let side = min(img.size.width, img.size.height)
            guard side > 0 else { return nil }
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let scale = edge / side
            let size = CGSize(width: img.size.width * scale, height: img.size.height * scale)
            return UIGraphicsImageRenderer(size: CGSize(width: edge, height: edge), format: format).image { _ in
                img.draw(in: CGRect(x: (edge - size.width) / 2, y: (edge - size.height) / 2, width: size.width, height: size.height))
            }.jpegData(compressionQuality: 0.85)
        }.value
    }
}

/// Naming a person: what is typed, with matching contacts offered underneath (like Photos). Choosing a contact
/// takes its name (and birthday) and links it.
struct PersonNamePrompt: View {
    let title: String
    @State var text: String
    /// The name, and the contact when one was chosen.
    let onSave: (String, ContactMatch?) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var access = ContactSearch.access
    @State private var matches: [ContactMatch] = []

    init(title: String, text: String, onSave: @escaping (String, ContactMatch?) -> Void) {
        self.title = title
        _text = State(initialValue: text)
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(String(localized: "Name"), text: $text)
                        .focused($focused)
                        .textContentType(.name)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit(save)
                } footer: {
                    if access == .denied {
                        Text(String(localized: "Allow access to Contacts in Settings to choose a name from your contacts."))
                    }
                }
                if !matches.isEmpty {
                    Section(String(localized: "Contacts")) {
                        ForEach(matches) { m in
                            Button { choose(m) } label: { row(m) }
                                .buttonStyle(.plain)
                        }
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button(String(localized: "Abbrechen")) { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "Sichern"), action: save).bold()
                        .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .task { try? await Task.sleep(for: .milliseconds(350)); focused = true }
        // the permission is asked when the field is first used, not when the sheet opens
        .onChange(of: focused) { _, on in
            guard on, access == .unknown else { return }
            Task { access = await ContactSearch.requestAccess() }
        }
        .task(id: "\(text)|\(access)") {
            guard access == .allowed else { matches = []; return }
            try? await Task.sleep(for: .milliseconds(150))   // typing: wait for a pause
            guard !Task.isCancelled else { return }
            let found = await ContactSearch.find(text)
            guard !Task.isCancelled else { return }
            matches = found
        }
    }

    private func row(_ m: ContactMatch) -> some View {
        HStack(spacing: 12) {
            Group {
                if let d = m.thumbnail, let img = UIImage(data: d) {
                    Image(uiImage: img).resizable().scaledToFill()
                } else {
                    Image(systemName: "person.crop.circle.fill").resizable().scaledToFit().foregroundStyle(.secondary)
                }
            }
            .frame(width: 36, height: 36).clipShape(Circle())
            Text(m.name).foregroundStyle(.primary)
            Spacer()
        }
        .contentShape(.rect)
    }

    private func save() {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        onSave(t, nil)   // typed: linked to no contact (only choosing one links it)
        dismiss()
    }

    private func choose(_ m: ContactMatch) {
        onSave(m.name, m); dismiss()
    }
}

/// Apples Kontaktauswahl direkt von UIKit aus zeigen: in einen SwiftUI-Bogen eingebettet blieb sie leer bzw. reagierte
/// nicht (GitHub #65 „link contact doesn't work“).
@MainActor enum ContactPicker {
    private static var delegate: Delegate?
    static func present(_ onPick: @escaping (CNContact) -> Void) {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive }),
              var top = scene.keyWindow?.rootViewController else { return }
        while let p = top.presentedViewController { top = p }
        let p = CNContactPickerViewController()
        let d = Delegate(onPick); delegate = d
        p.delegate = d
        top.present(p, animated: true)
    }
    @MainActor final class Delegate: NSObject, @preconcurrency CNContactPickerDelegate {
        let onPick: (CNContact) -> Void
        init(_ f: @escaping (CNContact) -> Void) { onPick = f }
        func contactPicker(_ picker: CNContactPickerViewController, didSelect contact: CNContact) {
            onPick(contact); ContactPicker.delegate = nil
        }
        func contactPickerDidCancel(_ picker: CNContactPickerViewController) { ContactPicker.delegate = nil }
    }
}

/// „Diese Person nicht vorschlagen“ wie in Fotos (GitHub #65): Fotos dieser Personen kommen nicht in Rückblicke und
/// empfohlene Fotos. Gemerkt je Gerät; die Foto-IDs werden je Sitzung einmal beim Server erfragt.
@MainActor enum NotFeatured {
    private static let key = "people.notFeatured"
    private static var cache: [String: Set<String>] = [:]
    static var people: Set<String> { Set(UserDefaults.standard.stringArray(forKey: key) ?? []) }
    static func contains(_ person: String) -> Bool { people.contains(person) }
    static func set(_ person: String, _ on: Bool) {
        var p = people
        if on { p.insert(person) } else { p.remove(person); cache[person] = nil }
        UserDefaults.standard.set(Array(p), forKey: key)
    }
    /// Alle Foto-IDs der ausgeschlossenen Personen
    static func assetIDs() async -> Set<String> {
        var out = Set<String>()
        for p in people {
            if let c = cache[p] { out.formUnion(c); continue }
            guard let list = try? await ImmichClient.shared.search(filter: ["personIds": ["any": [p]]], size: 200_000) else { continue }
            let ids = Set(list.map(\.id)); cache[p] = ids; out.formUnion(ids)
        }
        return out
    }
}
