import SwiftUI
import Photos
import LocalAuthentication
import CryptoKit
import ImageIO
import UIKit
import PhotosUI
import UniformTypeIdentifiers

struct GalleryItem: Identifiable {
    let id: String
    let local: PHAsset?
    let record: NormalRecord?
    let mapping: LocalMapping?

    var date: Date { local?.creationDate ?? record?.manifest.info.creation ?? .distantPast }
    var favorite: Bool { local?.isFavorite ?? record?.manifest.info.favorite ?? false }
    var mediaType: PHAssetMediaType {
        local?.mediaType ?? PHAssetMediaType(rawValue: record?.manifest.info.mediaType ?? 0) ?? .unknown
    }
    var proxied: Bool { mapping?.replacement != nil && local?.localIdentifier == mapping?.replacement }
}

struct VerifiedProxy: Identifiable {
    let id: UUID
    let savings: Int64
}

struct ShareFiles: Identifiable {
    let id = UUID()
    let directory: URL
    let files: [URL]
}

@MainActor
@Observable
final class LibraryStore: NSObject, PHPhotoLibraryChangeObserver {
    var items: [GalleryItem] = []
    var authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    var email: String?
    var quota: CloudQuota?
    var status: String?
    var progress: String?
    var privateStatus: String?
    var proxy: VerifiedProxy?
    var share: ShareFiles?
    var vaultSetupCode: String?
    var vaultItems: [PrivateItem] = []
    var vaultMore = false
    private(set) var unlocked = false
    private(set) var connected = false

    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private var ledger: AssetLedger?
    @ObservationIgnored private var cloud: DrimeProvider?
    @ObservationIgnored private var normal: NormalArchive?
    @ObservationIgnored private var vaultParent: CloudEntry?
    @ObservationIgnored private var vault: VaultArchive?
    @ObservationIgnored private var master: SymmetricKey?
    @ObservationIgnored private var authContext: LAContext?
    @ObservationIgnored private var records: [UUID: NormalRecord] = [:]
    @ObservationIgnored private var account: CloudAccount?
    @ObservationIgnored private var workBase: URL?
    @ObservationIgnored private var lastVaultActivity = Date.distantPast
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var vaultPage = 0
    @ObservationIgnored private var privateOperation = false
    @ObservationIgnored private var initialized = false

    private let defaults = UserDefaults.standard

    var rootName: String {
        get { defaults.string(forKey: "root-name") ?? "CloudRoll Library" }
        set { defaults.set(newValue, forKey: "root-name") }
    }
    var cellular: Bool {
        get { defaults.bool(forKey: "cellular") }
        set { defaults.set(newValue, forKey: "cellular") }
    }
    var fetchICloud: Bool {
        get { defaults.bool(forKey: "icloud-originals") }
        set { defaults.set(newValue, forKey: "icloud-originals") }
    }
    private var device: String {
        if let id = defaults.string(forKey: "photos-device") { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: "photos-device")
        return id
    }

    func start() {
        guard !initialized else { refreshLibrary(); return }
        initialized = true
        do {
            let files = FileManager.default
            let support = try files.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                        appropriateFor: nil, create: true)
            let app = support.appendingPathComponent("CloudRoll", isDirectory: true)
            try files.createDirectory(at: app, withIntermediateDirectories: true,
                                      attributes: [.protectionKey: FileProtectionType.complete])
            var excluded = app
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try excluded.setResourceValues(values)
            let work = app.appendingPathComponent("Staging", isDirectory: true)
            if files.fileExists(atPath: work.path) { try files.removeItem(at: work) }
            try files.createDirectory(at: work, withIntermediateDirectories: true,
                                      attributes: [.protectionKey: FileProtectionType.complete])
            workBase = work
            ledger = try AssetLedger(file: app.appendingPathComponent("library.sqlite"),
                                     privacyKey: Secrets.localQuarantineKey())
            PHPhotoLibrary.shared().register(self)
            refreshLibrary()
            if let bytes = try Secrets.read(Secrets.token), let token = String(data: bytes, encoding: .utf8) {
                connect(token, root: rootName)
            }
        } catch {
            initialized = false
            status = RollError.message(error)
        }
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor [weak self] in self?.refreshLibrary() }
    }

    func requestPhotos() {
        Task {
            authorization = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            refreshLibrary()
        }
    }

    private func stage() throws -> URL {
        guard let workBase else { throw RollError.missing }
        return try Staging.directory(in: workBase)
    }

    private func needLedger() throws -> AssetLedger {
        guard let ledger else { throw RollError.missing }
        return ledger
    }

    private func perform(_ label: String, isPrivate: Bool = false, _ body: @escaping () async throws -> Void) {
        guard operation == nil else {
            if isPrivate { privateStatus = RollError.busy.localizedDescription }
            else { status = RollError.busy.localizedDescription }
            return
        }
        if isPrivate { privateStatus = nil } else { status = nil }
        privateOperation = isPrivate
        progress = isPrivate ? "Working in Hidden" : label
        operation = Task {
            defer {
                operation = nil
                privateOperation = false
                progress = nil
                refreshLibrary()
            }
            do { try await body() }
            catch {
                if isPrivate {
                    if !Task.isCancelled { privateStatus = RollError.message(error) }
                } else {
                    status = RollError.message(error)
                }
            }
        }
    }

    func pause() { operation?.cancel() }

    func connect(_ input: String, root name: String) {
        let token = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, !token.contains(where: { $0.isWhitespace }),
              !name.isEmpty, name.count <= 100, !name.contains("/"), name != ".", name != ".." else {
            status = "Enter a Drime token and a valid folder name."
            return
        }
        perform("Connecting to Drime") {
            let provider = DrimeProvider(token: token, cellular: self.cellular)
            let account = try await provider.account()
            let root = try await provider.folder(named: name, in: nil)
            let originals = try await provider.folder(named: "Originals", in: root)
            let vaultParent = try await provider.folder(named: "Vault", in: root)
            try Task.checkCancellation()
            try Secrets.save(Data(token.utf8), name: Secrets.token)
            self.lock()
            self.rootName = name
            self.account = account
            self.cloud = provider
            self.vaultParent = vaultParent
            self.normal = NormalArchive(cloud: provider, root: originals)
            self.records = [:]
            self.proxy = nil
            self.email = account.email
            self.connected = true
            self.quota = try? await provider.quota()
            try await self.reloadCloud()
        }
    }

    func disconnect() {
        guard operation == nil else { status = RollError.busy.localizedDescription; return }
        do {
            try Secrets.remove(Secrets.token)
            lock()
            records = [:]
            normal = nil
            cloud = nil
            vaultParent = nil
            email = nil
            quota = nil
            account = nil
            proxy = nil
            dismissShare()
            connected = false
            refreshLibrary()
        } catch { status = RollError.message(error) }
    }

    func syncCloud() {
        perform("Refreshing Drime library") { try await self.reloadCloud() }
    }

    private func reloadCloud() async throws {
        guard let normal else { throw RollError.connectionRequired }
        let ledger = try needLedger()
        let quarantined = try ledger.quarantined()
        let work = try stage()
        defer { try? FileManager.default.removeItem(at: work) }
        var result: [UUID: NormalRecord] = [:]
        // Exclude protected logical IDs before manifest downloads where local mappings are available.
        let folders = try await normal.cloud.children(of: normal.root)
        let withheld = Set(folders.compactMap { folder -> UUID? in
            guard let id = UUID(uuidString: folder.name),
                  quarantined.contains(ledger.fingerprint(id.uuidString)) else { return nil }
            return id
        })
        for record in try await normal.records(work: work, excluding: withheld) {
            result[record.manifest.asset] = record
        }
        records = result
        refreshLibrary()
    }

    func refreshLibrary() {
        authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard let ledger else { items = []; return }
        do {
            let mappings = try ledger.mappings()
            let quarantined = try ledger.quarantined()
            let assets = PhotoLibrary.assets().filter {
                !quarantined.contains(ledger.fingerprint($0.localIdentifier))
            }
            let byId = Dictionary(uniqueKeysWithValues: assets.map { ($0.localIdentifier, $0) })
            var mapped = Set<String>()
            var logical = Set<UUID>()
            var result: [GalleryItem] = []
            for row in mappings where row.account == account?.id {
                let record = records[row.asset]
                // An unverified second version stays linked to the earlier archive.
                let local = byId[row.restored ?? ""] ?? byId[row.source] ?? byId[row.replacement ?? ""]
                if local != nil || record != nil {
                    result.append(GalleryItem(id: row.asset.uuidString, local: local, record: record, mapping: row))
                    mapped.formUnion([row.source, row.replacement, row.restored].compactMap { $0 })
                    logical.insert(row.asset)
                }
            }
            for asset in assets where !mapped.contains(asset.localIdentifier) {
                if Self.isProxy(asset) { continue }
                result.append(GalleryItem(id: asset.localIdentifier, local: asset, record: nil, mapping: nil))
            }
            for (id, record) in records where !logical.contains(id) &&
                !quarantined.contains(ledger.fingerprint(id.uuidString)) {
                result.append(GalleryItem(id: id.uuidString, local: nil, record: record, mapping: nil))
            }
            items = result.sorted { ($0.date, $0.id) > ($1.date, $1.id) }
        } catch {
            items = []
            status = RollError.message(error)
        }
    }

    private static func isProxy(_ asset: PHAsset) -> Bool {
        PHAssetResource.assetResources(for: asset).contains {
            $0.originalFilename.hasPrefix("CloudRollProxy-v1-")
        }
    }

    func backUp(_ selected: [GalleryItem]) {
        perform("Preparing original backup") {
            guard let normal = self.normal, let account = self.account else { throw RollError.connectionRequired }
            for (index, item) in selected.enumerated() {
                try Task.checkCancellation()
                guard let local = item.local, !Self.isProxy(local) else { continue }
                self.progress = "Backing up \(index + 1) of \(selected.count)"
                try await self.backUpOne(local, archive: normal, account: account.id)
            }
            self.defaults.set(Date().timeIntervalSince1970, forKey: "last-backup")
            self.status = "Verified backup finished."
        }
    }

    private func backUpOne(_ asset: PHAsset, archive: NormalArchive, account: Int64) async throws {
        let ledger = try needLedger()
        guard try !tryIsQuarantined(asset.localIdentifier, ledger: ledger) else { throw RollError.locked }
        let id = asset.localIdentifier
        let info = PhotoLibrary.info(asset)
        let prior = try ledger.mappings().first { $0.account == account && ($0.source == id || $0.restored == id) }
        if let prior, prior.info == info, prior.state == .verified,
           let record = records[prior.asset], record.manifest.revision == prior.revision {
            try await archive.verify(record)
            return
        }
        guard prior?.replacement == nil else { throw RollError.conflict }
        var row = prior ?? LocalMapping(account: account, asset: UUID(), revision: UUID(), recorded: Date(),
                                        info: info, source: id, state: .discovered)
        // A failed transfer can reconcile the same names when its source version has not changed.
        if row.info != info || row.state == .verified {
            row.revision = UUID()
            row.recorded = Date()
            row.info = info
        }
        row.state = .exporting
        try ledger.save(row)
        let work = try stage()
        defer { try? FileManager.default.removeItem(at: work) }
        let resources = try await PhotoLibrary.originals(asset, in: work, network: fetchICloud)
        guard let current = PhotoLibrary.asset(id), PhotoLibrary.info(current) == info else { throw RollError.changed }
        row.state = .uploading
        try ledger.save(row)
        let record = try await archive.commit(asset: row.asset, revision: row.revision, recorded: row.recorded,
                                              info: row.info, staged: resources, work: work)
        row.state = .verified
        try ledger.save(row)
        records[row.asset] = record
        refreshLibrary()
    }

    private func tryIsQuarantined(_ id: String, ledger: AssetLedger) throws -> Bool {
        try ledger.quarantined().contains(ledger.fingerprint(id))
    }

    func prepareProxy(_ item: GalleryItem, edge: Int, quality: Double) {
        perform("Creating an optimized copy") {
            let ledger = try self.needLedger()
            guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw RollError.permissions }
            guard let archive = self.normal, let current = item.local, var row = item.mapping,
                  let record = item.record, row.revision == record.manifest.revision,
                  row.restored == nil, row.source == current.localIdentifier,
                  row.state == .verified, !current.isFavorite,
                  PhotoLibrary.basicStill(current, resources: PHAssetResource.assetResources(for: current)),
                  record.manifest.resources.count == 1 else { throw RollError.unsupported }
            let work = try self.stage()
            defer { try? FileManager.default.removeItem(at: work) }
            try await archive.verify(record)
            let local = try await PhotoLibrary.originals(current, in: work, network: self.fetchICloud)
            guard local.map(\.digest) == record.manifest.resources.map(\.digest),
                  PhotoLibrary.info(current) == record.manifest.info,
                  let original = local.first else { throw RollError.changed }
            let name = "CloudRollProxy-v1-" + row.asset.uuidString + ".heic"
            let file = work.appendingPathComponent(name)
            try await Task.detached {
                try PhotoLibrary.makeProxy(original.file, to: file, edge: edge, quality: quality)
            }.value
            let digest = try FileDigest.read(file)
            guard digest.length < original.digest.length else { throw RollError.noSavings }
            try Task.checkCancellation()
            row.state = .creatingProxy
            row.proxyDigest = digest
            try ledger.save(row)
            let proxyResource = StagedResource(descriptor: .init(filename: name, uti: UTType.heic.identifier,
                type: PHAssetResourceType.photo.rawValue), file: file, digest: digest)
            row.replacement = try await PhotoLibrary.importResources([proxyResource], info: row.info)
            row.state = .proxyPending
            try ledger.save(row)
            try await self.validateProxy(row, work: work)
            self.proxy = VerifiedProxy(id: row.asset, savings: original.digest.length - digest.length)
        }
    }

    private func validateProxy(_ row: LocalMapping, work: URL) async throws {
        guard let id = row.replacement, let proxy = PhotoLibrary.asset(id), Self.isProxy(proxy),
              let digest = row.proxyDigest else { throw RollError.integrity }
        let info = PhotoLibrary.info(proxy)
        guard info.creation == row.info.creation, info.latitude == row.info.latitude,
              info.longitude == row.info.longitude, info.favorite == row.info.favorite,
              Set(row.info.albums.map(\.id)).isSubset(of: Set(info.albums.map(\.id))) else {
            throw RollError.integrity
        }
        let bytes = try await PhotoLibrary.originals(proxy, in: work, network: fetchICloud)
        guard bytes.map(\.digest) == [digest] else { throw RollError.integrity }
    }

    func reviewProxy(_ item: GalleryItem) {
        guard let row = item.mapping, row.state == .proxyPending,
              let before = item.record?.manifest.resources.first?.digest.length,
              let after = row.proxyDigest?.length else { return }
        proxy = VerifiedProxy(id: row.asset, savings: before - after)
    }

    func removeOriginal(_ approval: VerifiedProxy) {
        proxy = nil
        perform("Rechecking the archive and proxy") {
            let ledger = try self.needLedger()
            guard let account = self.account, let archive = self.normal,
                  let record = self.records[approval.id],
                  var row = try ledger.mappings().first(where: { $0.account == account.id && $0.asset == approval.id }),
                  row.state == .proxyPending, row.revision == record.manifest.revision,
                  let source = PhotoLibrary.asset(row.source),
                  PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw RollError.changed }
            let work = try self.stage()
            defer { try? FileManager.default.removeItem(at: work) }
            // Confirm the real download path and every byte again before asking Photos to delete.
            _ = try await archive.restore(record, to: work)
            let sourceFiles = try await PhotoLibrary.originals(source, in: work, network: self.fetchICloud)
            guard sourceFiles.map(\.digest) == record.manifest.resources.map(\.digest) else { throw RollError.changed }
            try await self.validateProxy(row, work: work)
            try await PhotoLibrary.approvedRemoval(id: row.source, expected: row.info)
            row.state = .optimized
            try ledger.save(row)
            self.status = "Photos accepted removal. Recently Deleted may still retain the original."
        }
    }

    func originalFiles(for item: GalleryItem, restore: Bool) {
        perform(restore ? "Restoring verified originals" : "Preparing original files to share") {
            guard let archive = self.normal, let record = item.record,
                  let account = self.account else { throw RollError.connectionRequired }
            let work = try self.stage()
            var keep = false
            defer { if !keep { try? FileManager.default.removeItem(at: work) } }
            let files = try await archive.restore(record, to: work)
            if restore {
                if let old = item.mapping?.restored, PhotoLibrary.asset(old) != nil { throw RollError.conflict }
                var row = item.mapping ?? LocalMapping(account: account.id, asset: record.manifest.asset,
                    revision: record.manifest.revision, recorded: record.manifest.recorded,
                    info: record.manifest.info, source: "", state: .verified)
                let id = try await PhotoLibrary.importResources(files, info: record.manifest.info)
                if row.source.isEmpty { row.source = id }
                row.restored = id
                try self.needLedger().save(row)
                self.status = "Original resources saved to Photos with a new local identifier."
            } else {
                self.dismissShare()
                self.share = ShareFiles(directory: work, files: files.map(\.file))
                keep = true
            }
        }
    }

    func dismissShare() {
        if let share { try? FileManager.default.removeItem(at: share.directory) }
        share = nil
    }

    func normalPreview(_ record: NormalRecord) async throws -> UIImage {
        guard let normal, let resource = record.manifest.resources.first(where: { $0.descriptor.type == 1 }) else {
            throw RollError.unsupported
        }
        let work = try stage()
        defer { try? FileManager.default.removeItem(at: work) }
        let file = work.appendingPathComponent("display")
        try await normal.cloud.download(resource.entry, to: file)
        guard try FileDigest.read(file) == resource.digest,
              let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { throw RollError.integrity }
        return try Self.displayImage(source, edge: 3072)
    }

    // MARK: Vault

    private func authenticate(_ reason: String) async throws -> LAContext {
        let context = try Secrets.biometrics()
        authContext = context
        guard try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason) else {
            throw RollError.locked
        }
        try Task.checkCancellation()
        return context
    }

    func generateRecoveryCode() {
        guard operation == nil, !unlocked else { return }
        vaultSetupCode = VaultCrypto.newRecoveryCode()
    }

    func enableVault(confirmation: String) {
        guard let code = vaultSetupCode, confirmation.trimmingCharacters(in: .whitespacesAndNewlines) == code else {
            privateStatus = "Enter the saved recovery code to confirm it."
            return
        }
        perform("Setting up Hidden", isPrivate: true) {
            let context = try await self.authenticate("Protect your CloudRoll Hidden vault")
            defer { context.invalidate() }
            guard let cloud = self.cloud, let parent = self.vaultParent else { throw RollError.connectionRequired }
            let key = SymmetricKey(size: .bits256)
            let work = try self.stage()
            defer { try? FileManager.default.removeItem(at: work) }
            let vault = try await VaultArchive.load(cloud: cloud, parent: parent, create: true)
            try await vault.provision(master: key, code: code, work: work)
            try Task.checkCancellation()
            try Secrets.save(key.withUnsafeBytes { Data($0) }, name: self.vaultKeyName(vault), biometric: true)
            self.vaultSetupCode = nil
            try await self.openVault(vault, master: key)
        }
    }

    func unlock() {
        perform("Unlocking Hidden", isPrivate: true) {
            let context = try await self.authenticate("Unlock CloudRoll Hidden")
            defer { context.invalidate() }
            let vault = try await self.existingVault()
            guard let bytes = try Secrets.read(self.vaultKeyName(vault), context: context), bytes.count == 32 else {
                throw RollError.locked
            }
            try await self.openVault(vault, master: SymmetricKey(data: bytes))
        }
    }

    func recover(_ code: String) {
        perform("Recovering Hidden", isPrivate: true) {
            let context = try await self.authenticate("Authorize recovery on this device")
            defer { context.invalidate() }
            let vault = try await self.existingVault()
            let work = try self.stage()
            defer { try? FileManager.default.removeItem(at: work) }
            let key = try await vault.recover(code: code, work: work)
            try Task.checkCancellation()
            let name = try self.vaultKeyName(vault)
            try Secrets.remove(name)
            try Secrets.save(key.withUnsafeBytes { Data($0) }, name: name, biometric: true)
            try await self.openVault(vault, master: key)
        }
    }

    private func existingVault() async throws -> VaultArchive {
        guard let cloud, let vaultParent else { throw RollError.connectionRequired }
        return try await VaultArchive.load(cloud: cloud, parent: vaultParent, create: false)
    }

    private func vaultKeyName(_ vault: VaultArchive) throws -> String {
        guard let account else { throw RollError.connectionRequired }
        return "vault-\(account.id)-\(vault.id.uuidString)"
    }

    private func openVault(_ vault: VaultArchive, master: SymmetricKey) async throws {
        let work = try stage()
        defer { try? FileManager.default.removeItem(at: work) }
        let first = try await vault.page(1, master: master, work: work)
        try Task.checkCancellation()
        self.vault = vault
        self.master = master
        vaultItems = first.items
        vaultPage = 1
        vaultMore = first.more
        unlocked = true
        touchVault()
    }

    func moreVault() {
        perform("Loading Hidden", isPrivate: true) {
            guard let vault = self.vault, let master = self.master, self.vaultMore else { throw RollError.locked }
            let work = try self.stage()
            defer { try? FileManager.default.removeItem(at: work) }
            let next = try await vault.page(self.vaultPage + 1, master: master, work: work)
            try Task.checkCancellation()
            let known = Set(self.vaultItems.map(\.id))
            self.vaultItems.append(contentsOf: next.items.filter { !known.contains($0.id) })
            self.vaultPage += 1
            self.vaultMore = next.more
            self.touchVault()
        }
    }

    func lock() {
        if privateOperation { operation?.cancel() }
        authContext?.invalidate()
        authContext = nil
        generation = UUID()
        unlocked = false
        vaultSetupCode = nil
        vault = nil
        master = nil
        vaultItems = []
        vaultPage = 0
        vaultMore = false
        privateStatus = nil
    }

    func touchVault() { lastVaultActivity = Date() }

    func checkTimeout(seconds: Double) {
        if unlocked && Date().timeIntervalSince(lastVaultActivity) >= seconds { lock() }
    }

    func hide(_ item: GalleryItem) {
        perform("Encrypting originals", isPrivate: true) {
            guard let vault = self.vault, let master = self.master,
                  let original = item.local, !item.proxied, !Self.isProxy(original),
                  item.mapping?.replacement == nil else { throw RollError.unsupported }
            let ledger = try self.needLedger()
            let id = original.localIdentifier
            let related = try ledger.mappings().filter { $0.source == id || $0.restored == id || $0.replacement == id }
            let hadPriorArchive = item.record != nil || related.contains { $0.state != .discovered }
            try ledger.quarantine(local: id, related: related)
            for row in related { self.records.removeValue(forKey: row.asset) }
            self.refreshLibrary()
            let work = try self.stage()
            defer { try? FileManager.default.removeItem(at: work) }
            let info = PhotoLibrary.info(original)
            var resources: [VaultResource] = []
            for resource in PHAssetResource.assetResources(for: original) {
                try Task.checkCancellation()
                let object = UUID()
                let file = work.appendingPathComponent(object.uuidString)
                let digest = try await PhotoLibrary.encrypt(resource, to: file, master: master, id: object,
                                                            network: self.fetchICloud)
                resources.append(try await vault.uploadCiphertext(file, id: object,
                    descriptor: PhotoLibrary.descriptor(resource), digest: digest, master: master, work: work))
                try FileManager.default.removeItem(at: file)
            }
            guard let current = PhotoLibrary.asset(id), PhotoLibrary.info(current) == info else { throw RollError.changed }
            let entry = PrivateItem(schema: 1, id: UUID(), info: info, resources: resources,
                                    fullSource: true, priorNormalArchive: hadPriorArchive,
                                    localSource: id, sourceDevice: self.device)
            try await vault.commit(entry, master: master, work: work)
            try Task.checkCancellation()
            self.vaultItems.insert(entry, at: 0)
            self.touchVault()
            self.privateStatus = "Vault backed up — cleanup pending. The source is still in Apple Photos."
        }
    }

    func importPicker(_ selection: PhotosPickerItem) {
        perform("Encrypting picker selection", isPrivate: true) {
            guard let vault = self.vault, let master = self.master else { throw RollError.locked }
            guard let image = try await selection.loadTransferable(type: Data.self), !image.isEmpty,
                  image.count <= 32 * 1024 * 1024,
                  let type = selection.supportedContentTypes.first(where: { $0.conforms(to: .image) }) else {
                throw RollError.unsupported
            }
            try Task.checkCancellation()
            let work = try self.stage()
            defer { try? FileManager.default.removeItem(at: work) }
            let id = UUID()
            let file = work.appendingPathComponent(id.uuidString)
            let writer = try VaultCrypto.Writer(master: master, id: id, domain: .resource, file: file)
            try writer.append(image)
            let digest = try writer.finish()
            let descriptor = MediaResource(filename: "Selected image." + (type.preferredFilenameExtension ?? "img"),
                                           uti: type.identifier, type: PHAssetResourceType.photo.rawValue)
            let resource = try await vault.uploadCiphertext(file, id: id, descriptor: descriptor,
                                                             digest: digest, master: master, work: work)
            let entry = PrivateItem(schema: 1, id: UUID(), info: nil, resources: [resource], fullSource: false,
                                    priorNormalArchive: false, localSource: nil, sourceDevice: nil)
            try await vault.commit(entry, master: master, work: work)
            try Task.checkCancellation()
            self.vaultItems.insert(entry, at: 0)
            self.touchVault()
            self.privateStatus = "An encrypted picker rendition was saved. Keep the Apple Photos original because fidelity could not be established."
        }
    }

    func vaultImage(_ item: PrivateItem, edge: Int) async throws -> UIImage {
        guard let vault, let master, unlocked,
              let resource = item.resources.first(where: { $0.descriptor.type == 1 }) else { throw RollError.unsupported }
        let scope = generation
        let work = try stage()
        defer { try? FileManager.default.removeItem(at: work) }
        let clear = try await vault.original(resource, master: master, work: work, limit: 32 * 1024 * 1024)
        try Task.checkCancellation()
        guard unlocked, generation == scope,
              let source = CGImageSourceCreateWithData(clear as CFData, nil) else { throw RollError.locked }
        return try Self.displayImage(source, edge: edge)
    }

    private static func displayImage(_ source: CGImageSource, edge: Int) throws -> UIImage {
        guard let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: edge
        ] as CFDictionary) else { throw RollError.unsupported }
        return UIImage(cgImage: decoded)
    }

    func requestVaultRemoval(_ item: PrivateItem) {
        perform("Verifying private archive", isPrivate: true) {
            guard let vault = self.vault, let master = self.master, item.fullSource,
                  item.sourceDevice == self.device, let id = item.localSource, let info = item.info,
                  let asset = PhotoLibrary.asset(id),
                  PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw RollError.permissions }
            let context = try await self.authenticate("Approve removal of the verified Photos source")
            defer { context.invalidate() }
            let work = try self.stage()
            defer { try? FileManager.default.removeItem(at: work) }
            try await vault.verify(item, master: master, work: work)
            let originals = PHAssetResource.assetResources(for: asset)
            guard originals.map(PhotoLibrary.descriptor) == item.resources.map(\.descriptor) else { throw RollError.changed }
            for (source, archived) in zip(originals, item.resources) {
                let temp = work.appendingPathComponent(UUID().uuidString)
                let actual = try await PhotoLibrary.encrypt(source, to: temp, master: master, id: UUID(),
                                                            network: self.fetchICloud)
                try FileManager.default.removeItem(at: temp)
                guard actual == archived.digest else { throw RollError.changed }
            }
            try await PhotoLibrary.approvedRemoval(id: id, expected: info)
            self.privateStatus = item.priorNormalArchive
                ? "Vault backed up — cleanup pending. Review earlier normal backups in Drime and Recently Deleted in Photos."
                : "Photos accepted removal. Check Recently Deleted and other devices for remaining copies."
            self.touchVault()
        }
    }

    func unhideCopy(_ item: PrivateItem) {
        perform("Writing a normal archive", isPrivate: true) {
            guard let vault = self.vault, let master = self.master, let normal = self.normal,
                  let info = item.info, item.fullSource else { throw RollError.unsupported }
            let context = try await self.authenticate("Authorize leaving vault protection")
            defer { context.invalidate() }
            let work = try self.stage()
            defer { try? FileManager.default.removeItem(at: work) }
            var files: [StagedResource] = []
            for resource in item.resources {
                let file = work.appendingPathComponent(UUID().uuidString)
                try Staging.write(Data(), to: file)
                let output = try FileHandle(forWritingTo: file)
                defer { try? output.close() }
                try await vault.readOriginal(resource, master: master, work: work) {
                    try output.write(contentsOf: $0)
                }
                try output.close()
                files.append(StagedResource(descriptor: resource.descriptor, file: file, digest: resource.digest))
            }
            let record = try await normal.commit(asset: UUID(), revision: UUID(), recorded: Date(), info: info,
                                                 staged: files, work: work)
            try await normal.verify(record)
            self.records[record.manifest.asset] = record
            self.touchVault()
            self.privateStatus = "Verified normal archive created. The encrypted copy remains in Hidden."
        }
    }
}
