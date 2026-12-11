import SwiftUI
import UIKit
import Photos
import AVKit

struct LibraryScreen: View {
    let store: LibraryStore
    let favoriteOnly: Bool
    let album: String?
    let albumMembers: Set<String>
    let mediaFilter: PHAssetMediaType?
    @State private var newest = true
    @State private var columns = 3
    @State private var query = ""
    @State private var dateScope = DateScope.all
    @State private var datedYear = Calendar.current.component(.year, from: .now)
    @State private var selection = Set<String>()
    @State private var selecting = false
    @State private var viewer: GalleryItem?
    @AppStorage("proxy-edge") private var edge = 1440
    @AppStorage("proxy-quality") private var quality = 0.75

    private enum DateScope: String, CaseIterable, Identifiable {
        case all = "All Dates", month = "This Month", year = "Year"
        var id: Self { self }
    }

    init(store: LibraryStore, favoriteOnly: Bool = false, album: String? = nil,
         albumMembers: Set<String> = [], mediaFilter: PHAssetMediaType? = nil) {
        self.store = store
        self.favoriteOnly = favoriteOnly
        self.album = album
        self.albumMembers = albumMembers
        self.mediaFilter = mediaFilter
    }

    private var title: String {
        if favoriteOnly { return "Favorites" }
        if let album { return album }
        if mediaFilter == .video { return "Videos" }
        if mediaFilter == .image { return "Photos" }
        return "Library"
    }

    private var filtered: [GalleryItem] {
        let calendar = Calendar.current
        let results = store.items.filter { item in
            if favoriteOnly && !item.favorite { return false }
            if let mediaFilter, item.mediaType != mediaFilter { return false }
            if let album {
                if let local = item.local {
                    if !albumMembers.contains(local.localIdentifier) { return false }
                } else if item.record?.manifest.info.albums.contains(where: { $0.title == album }) != true {
                    return false
                }
            }
            if dateScope == .month && !calendar.isDate(item.date, equalTo: .now, toGranularity: .month) { return false }
            if dateScope == .year && calendar.component(.year, from: item.date) != datedYear { return false }
            return query.isEmpty || item.date.formatted(date: .abbreviated, time: .omitted).localizedCaseInsensitiveContains(query)
                || item.record?.manifest.resources.contains {
                    $0.descriptor.filename.localizedCaseInsensitiveContains(query)
                } == true
        }
        return newest ? results : Array(results.reversed())
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let progress = store.progress, progress != "Working in Hidden" {
                    HStack {
                        ProgressView()
                        Text(progress)
                        Spacer()
                        Button("Pause") { store.pause() }
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .font(.subheadline)
                }
                if let status = store.status, !status.isEmpty {
                    Text(status).font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
                }
                if dateScope == .year {
                    Stepper("Year \(datedYear.formatted(.number.grouping(.never)))",
                            value: $datedYear, in: 1900...2200)
                        .padding(.horizontal)
                }
                if filtered.isEmpty && store.isLoadingLibrary {
                    ProgressView("Loading Photos…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityIdentifier("loadingPhotos")
                } else if filtered.isEmpty {
                    ContentUnavailableView {
                        Label("No Photos to Show", systemImage: "photo.on.rectangle")
                    } description: {
                        Text("Allow Photos access or connect to Drime to see your library.")
                    } actions: {
                        if store.authorization == .notDetermined {
                            Button("Allow Photos Access") { store.requestPhotos() }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                } else {
                    NativeGallery(items: filtered, columns: $columns, selection: selection) { item in
                        if selecting {
                            if selection.contains(item.id) { selection.remove(item.id) }
                            else { selection.insert(item.id) }
                        } else {
                            viewer = item
                        }
                    }
                }
            }
            .navigationTitle(title)
            .searchable(text: $query, prompt: "Date or archived filename")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Toggle("Newest First", isOn: $newest)
                        Picker("Date", selection: $dateScope) {
                            ForEach(DateScope.allCases) { Text($0.rawValue).tag($0) }
                        }
                        Picker("Grid Columns", selection: $columns) {
                            ForEach([1, 3, 5, 9], id: \.self) { Text(String($0)).tag($0) }
                        }
                    } label: { Label("Library Options", systemImage: "line.3.horizontal.decrease") }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(selecting ? "Done" : "Select") {
                        selecting.toggle()
                        selection = []
                    }
                    .disabled(filtered.isEmpty)
                }
                if selecting {
                    ToolbarItem(placement: .bottomBar) {
                        Button("Back Up Selected (\(selection.count))") {
                            store.backUp(filtered.filter { selection.contains($0.id) })
                            selection = []
                            selecting = false
                        }
                        .disabled(selection.isEmpty || !store.connected)
                    }
                }
            }
            .fullScreenCover(item: $viewer) { initial in
                LibraryViewer(store: store, sequence: filtered, start: initial.id, edge: edge, quality: quality)
            }
        }
    }
}

private struct NativeGallery: UIViewRepresentable {
    let items: [GalleryItem]
    @Binding var columns: Int
    let selection: Set<String>
    let open: (GalleryItem) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UICollectionView {
        let view = UICollectionView(frame: .zero, collectionViewLayout: GridLayout())
        view.accessibilityIdentifier = "libraryGrid"
        view.backgroundColor = .clear
        view.dataSource = context.coordinator
        view.delegate = context.coordinator
        view.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "tile")
        view.addGestureRecognizer(UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pinch)))
        return view
    }

    func updateUIView(_ view: UICollectionView, context: Context) {
        let layout = view.collectionViewLayout as? GridLayout
        let previous = context.coordinator.parent
        let previousColumns = layout?.columns
        context.coordinator.parent = self
        layout?.columns = columns
        layout?.ratio = { [weak coordinator = context.coordinator] index in
            guard let items = coordinator?.parent.items, items.indices.contains(index),
                  let asset = items[index].local, asset.pixelHeight > 0 else { return 1 }
            return CGFloat(asset.pixelWidth) / CGFloat(asset.pixelHeight)
        }
        if previousColumns != columns || previous.selection != selection
            || previous.items.count != items.count || zip(previous.items, items).contains(where: { before, after in
                before.id != after.id || before.local?.modificationDate != after.local?.modificationDate ||
                before.record?.digest != after.record?.digest || before.local?.localIdentifier != after.local?.localIdentifier
            }) {
            layout?.invalidateLayout()
            view.reloadData()
        }
    }

    final class Coordinator: NSObject, UICollectionViewDataSource, UICollectionViewDelegate {
        var parent: NativeGallery
        init(_ parent: NativeGallery) { self.parent = parent }

        @objc func pinch(_ gesture: UIPinchGestureRecognizer) {
            guard gesture.state == .ended, gesture.scale > 1.15 || gesture.scale < 0.85 else { return }
            let steps = [1, 3, 5, 9]
            let index = steps.firstIndex(of: parent.columns) ?? 1
            parent.columns = steps[max(0, min(steps.count - 1, index + (gesture.scale < 1 ? 1 : -1)))]
            UISelectionFeedbackGenerator().selectionChanged()
        }

        func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
            parent.items.count
        }

        func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "tile", for: indexPath)
            let item = parent.items[indexPath.item]
            let selected = parent.selection.contains(item.id)
            cell.contentConfiguration = UIHostingConfiguration {
                GalleryTile(item: item, selected: selected)
                    .id(item.local?.localIdentifier ?? item.id)
            }.margins(.all, 0)
            cell.accessibilityIdentifier = item.id
            cell.accessibilityLabel = item.date.formatted(date: .abbreviated, time: .omitted)
            cell.accessibilityTraits = selected ? [.button, .selected] : [.button]
            return cell
        }

        func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
            collectionView.deselectItem(at: indexPath, animated: false)
            guard parent.items.indices.contains(indexPath.item) else { return }
            parent.open(parent.items[indexPath.item])
        }
    }
}

private struct GalleryTile: View {
    let item: GalleryItem
    let selected: Bool
    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Rectangle().fill(.quaternary)
            #if DEBUG
            if let fixture = item.fixture {
                Image(uiImage: fixture).resizable().scaledToFill()
            }
            #endif
            if let local = item.local { PhotoThumbnail(asset: local, edge: 300, fill: true) }
            else {
                Image(systemName: "icloud").font(.title2)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if selected {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.white, .teal).font(.title3).padding(5)
            } else if item.mediaType == .video || item.local?.mediaSubtypes.contains(.photoLive) == true || item.proxied {
                Image(systemName: item.mediaType == .video ? "video.fill" :
                    item.proxied ? "arrow.down.right.and.arrow.up.left" : "livephoto")
                    .foregroundStyle(.white).padding(6).background(.black.opacity(0.55), in: Capsule()).padding(4)
            }
        }
        .clipped()
        .accessibilityHidden(true)
    }
}

struct PhotoThumbnail: View {
    let asset: PHAsset
    let edge: CGFloat
    var fill = false
    @State private var photo: UIImage?
    @State private var request: PHImageRequestID?
    @State private var requestKey = UUID()

    var body: some View {
        GeometryReader { size in
            if let photo {
                Image(uiImage: photo)
                    .resizable()
                    .aspectRatio(contentMode: fill ? .fill : .fit)
                    .frame(width: size.size.width, height: size.size.height)
                    .clipped()
            } else {
                Image(systemName: "photo")
                    .foregroundStyle(.secondary)
                    .frame(width: size.size.width, height: size.size.height)
            }
        }
        .onAppear {
            let options = PHImageRequestOptions()
            options.deliveryMode = fill ? .fastFormat : .opportunistic
            options.isNetworkAccessAllowed = false
            let id = UUID()
            requestKey = id
            request = PHImageManager.default().requestImage(for: asset,
                targetSize: CGSize(width: edge, height: edge), contentMode: fill ? .aspectFill : .aspectFit,
                options: options) { image, _ in
                    Task { @MainActor in
                        if requestKey == id { photo = image }
                    }
                }
        }
        .onDisappear {
            requestKey = UUID()
            if let request { PHImageManager.default().cancelImageRequest(request) }
            request = nil
            photo = nil
        }
    }
}

private struct LibraryViewer: View {
    @Environment(\.dismiss) private var dismiss
    let store: LibraryStore
    let sequence: [GalleryItem]
    let edge: Int
    let quality: Double
    @State private var selected: String
    @State private var showHide = false
    @State private var showInfo = false

    init(store: LibraryStore, sequence: [GalleryItem], start: String, edge: Int, quality: Double) {
        self.store = store
        self.sequence = sequence
        self.edge = edge
        self.quality = quality
        _selected = State(initialValue: start)
    }

    private var item: GalleryItem? {
        store.items.first { $0.id == selected }
    }

    var body: some View {
        NavigationStack {
            TabView(selection: $selected) {
                ForEach(sequence) { page in
                    Group {
                        if selected == page.id, let item {
                            OriginalPage(store: store, item: item)
                        } else {
                            Color.black
                        }
                    }.tag(page.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .background(.black)
            .navigationBarTitleDisplayMode(.inline)
            .navigationTitle(item?.date.formatted(date: .abbreviated, time: .omitted) ?? "Photo")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if let item {
                            Button("Info", systemImage: "info.circle") { showInfo = true }
                            if item.local != nil && !item.proxied {
                                Button("Back Up Original", systemImage: "icloud.and.arrow.up") { store.backUp([item]); dismiss() }
                            }
                            Button("Hide Privately", systemImage: "lock") { showHide = true }.disabled(!store.unlocked)
                            if item.record != nil {
                                Button("Share Original Files", systemImage: "square.and.arrow.up") {
                                    store.originalFiles(for: item, restore: false)
                                    dismiss()
                                }
                                Button("Restore Original to Photos", systemImage: "arrow.down.to.line") {
                                    store.originalFiles(for: item, restore: true)
                                    dismiss()
                                }
                                if item.mapping?.state == .verified {
                                    Button("Create Optimized Copy", systemImage: "arrow.down.right.and.arrow.up.left") {
                                        store.prepareProxy(item, edge: edge, quality: quality)
                                        dismiss()
                                    }
                                }
                                if item.mapping?.state == .creatingProxy {
                                    Button("Reconcile Optimized Copy", systemImage: "arrow.clockwise") {
                                        store.reconcileProxy(item)
                                        dismiss()
                                    }
                                }
                                if item.mapping?.state == .proxyPending {
                                    Button("Review Original Removal", systemImage: "checkmark.shield") {
                                        dismiss()
                                        Task { @MainActor in store.reviewProxy(item) }
                                    }
                                }
                            }
                        }
                    } label: { Label("Photo Actions", systemImage: "ellipsis.circle") }
                }
            }
            .alert("Hide privately?", isPresented: $showHide) {
                Button("Cancel", role: .cancel) {}
                Button("Encrypt and Archive") {
                    if let item { dismiss(); store.hide(item) }
                }
            } message: {
                Text("CloudRoll removes this item from its library immediately. Apple Photos and prior backups may still contain copies. Review cleanup in Hidden after the archive verifies.")
            }
            .sheet(isPresented: $showInfo) {
                if let item {
                    NavigationStack {
                        List {
                            LabeledContent("Created", value: item.date.formatted())
                            LabeledContent("Backup", value: item.record == nil ? "No verified archive" : "Archived")
                            if let record = item.record {
                                ForEach(Array(record.manifest.resources.enumerated()), id: \.offset) { entry in
                                    LabeledContent(entry.element.descriptor.filename,
                                                   value: entry.element.digest.length.formatted(.byteCount(style: .file)))
                                }
                            }
                        }
                        .navigationTitle("Photo Info")
                    }
                }
            }
        }
    }
}

private struct OriginalPage: View {
    let store: LibraryStore
    let item: GalleryItem
    @State private var image: UIImage?
    @State private var player: AVPlayer?
    @State private var videoDirectory: URL?
    @State private var playerRequest: PHImageRequestID?
    @State private var playerGeneration = UUID()
    @State private var showOriginal = false
    @State private var failed = false
    @State private var scale: CGFloat = 1

    var body: some View {
        ZStack {
            if let player {
                VideoPlayer(player: player)
            } else if let image {
                ZoomScroll(ratio: image.size.width / max(1, image.size.height),
                           pixelWidth: image.size.width, scale: $scale, onTap: {}) {
                    Image(uiImage: image).resizable().scaledToFit()
                }
            } else if let asset = item.local, item.mediaType == .image {
                PhotoThumbnail(asset: asset, edge: 2000)
            } else {
                ContentUnavailableView(failed ? "Preview Unavailable" : "Cloud Original", systemImage: "icloud")
                    .foregroundStyle(.white)
            }
            #if DEBUG
            if let fixture = item.fixture {
                Image(uiImage: fixture).resizable().scaledToFit().accessibilityIdentifier("syntheticPhoto")
            }
            #endif
            if item.record != nil, (item.mediaType == .image && image == nil)
                || (item.mediaType == .video && player == nil) {
                VStack {
                    Spacer()
                    Button(failed ? "Retry Original" : "Load Original") { showOriginal.toggle() }
                        .buttonStyle(.borderedProminent)
                }
                .padding()
            }
        }
        .task(id: showOriginal) {
            guard showOriginal, let record = item.record else { return }
            do {
                if item.mediaType == .video {
                    let media = try await store.normalVideo(record)
                    if Task.isCancelled {
                        try? FileManager.default.removeItem(at: media.directory)
                        return
                    }
                    videoDirectory = media.directory
                    player = AVPlayer(url: media.file)
                } else {
                    let loaded = try await store.normalPreview(record)
                    try Task.checkCancellation()
                    image = loaded
                }
                failed = false
            } catch {
                if !Task.isCancelled { failed = true; showOriginal = false }
            }
        }
        .onAppear {
            guard let asset = item.local, item.mediaType == .video else { return }
            let generation = UUID()
            playerGeneration = generation
            playerRequest = PHImageManager.default().requestPlayerItem(forVideo: asset, options: nil) { playerItem, _ in
                Task { @MainActor in
                    if playerGeneration == generation, let playerItem, player == nil {
                        player = AVPlayer(playerItem: playerItem)
                    }
                }
            }
        }
        .onDisappear {
            playerGeneration = UUID()
            if let playerRequest { PHImageManager.default().cancelImageRequest(playerRequest) }
            playerRequest = nil
            player?.pause()
            player = nil
            image = nil
            if let videoDirectory { try? FileManager.default.removeItem(at: videoDirectory) }
            videoDirectory = nil
        }
    }
}
