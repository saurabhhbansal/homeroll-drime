import SwiftUI
import Photos

@MainActor @Observable
final class FreeUp {
    static let shared = FreeUp()
    struct Plan {
        let assets: [PHAsset]
        let bytes: Int64
        let originals: [LibraryStore.RemovableOriginal]
    }
    enum Phase: Equatable { case idle, checking, done(Int, Int64), failed(String) }
    var phase: Phase = .idle

    func plan(olderThan days: Int, keepFavorites: Bool) async -> Plan? {
        phase = .checking
        let date = days > 0 ? Calendar.current.date(byAdding: .day, value: -days, to: Date()) : nil
        let candidates = BackupEngine.library.removableOriginals(olderThan: date, keepFavorites: keepFavorites)
        phase = .idle
        return Plan(assets: candidates.map(\.asset), bytes: candidates.reduce(0) { $0 + $1.bytes }, originals: candidates)
    }

    func delete(_ plan: Plan) async {
        phase = .checking
        do {
            try await BackupEngine.library.removeApprovedOriginals(plan.originals)
            phase = .done(plan.assets.count, plan.bytes)
        } catch {
            phase = .idle
        }
    }
}

struct FreeUpSection: View {
    @State private var free = FreeUp.shared
    @AppStorage("freeup.days") private var days = 30
    @AppStorage("freeup.keepFavorites") private var keepFavorites = true
    @State private var plan: FreeUp.Plan?

    var body: some View {
        Section {
            Picker(String(localized: "Fotos älter als"), selection: $days) {
                Text(String(localized: "7 Tage")).tag(7); Text(String(localized: "30 Tage")).tag(30)
                Text(String(localized: "1 Jahr")).tag(365); Text(String(localized: "Alle")).tag(0)
            }
            Toggle(String(localized: "Favoriten auf dem iPhone behalten"), isOn: $keepFavorites)
            Button {
                Task { plan = await free.plan(olderThan: days, keepFavorites: keepFavorites) }
            } label: {
                HStack {
                    Label(String(localized: "Speicher freigeben …"), systemImage: "externaldrive.badge.checkmark")
                    if free.phase == .checking { Spacer(); ProgressView() }
                }
            }
            .disabled(free.phase == .checking)
            if case .done(let n, let b) = free.phase {
                Text(n == 0 ? String(localized: "Nichts zu löschen – keine passenden Fotos, die schon auf dem Server liegen.")
                            : String(localized: "\(n) Objekte vom iPhone gelöscht · \(ByteCountFormatter.string(fromByteCount: b, countStyle: .file)) frei"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } header: { Text(String(localized: "iPhone-Speicher")) } footer: {
            Text(String(localized: "Löscht auf dem iPhone nur Fotos und Videos, die nachweislich auf deinem Server liegen. iOS fragt vorher nach, und in Apples Fotos-App liegen sie danach noch 30 Tage unter „Zuletzt gelöscht“. Achtung: Ist iCloud-Fotos eingeschaltet, löscht iOS sie auch dort."))
        }
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { (plan?.assets.count ?? 0) > 0 }, set: { if !$0 { plan = nil } }),
                            titleVisibility: .visible) {
            Button(String(localized: "Vom iPhone löschen"), role: .destructive) {
                if let p = plan { Task { await free.delete(p) } }
                plan = nil
            }
        } message: { Text(String(localized: "Auf deinem Server bleibt alles erhalten.")) }
        .onChange(of: plan?.assets.count) { _, n in if n == 0 { free.phase = .done(0, 0) } }
    }

    private var confirmTitle: String {
        guard let p = plan else { return "" }
        let size = ByteCountFormatter.string(fromByteCount: p.bytes, countStyle: .file)
        return String(localized: "\(p.assets.count) Objekte vom iPhone löschen (\(size))?")
    }
}
