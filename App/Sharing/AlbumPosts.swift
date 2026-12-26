import Photos
import PhotosUI
import SwiftUI

/// Adding photos to albums made in Apple's Photos (iCloud Shared Albums). PhotoKit lets no app change them; what there is
/// is Apple's own sheet "Add to Shared Album". The person confirms there, and iOS uploads, also with this app closed.
@MainActor @Observable
final class AlbumPosts {
    static let shared = AlbumPosts()
    private var posts: [String: AlbumPost] = [:]

    /// An album in iCloud, not one shared through Drime
    static func icloud(_ id: String) -> SharedAlbum? {
        guard SharedAlbums.shared.album(id) == nil, let a = PhotoIndex.shared.sharedAlbum(id), !a.localID.isEmpty else { return nil }
        return a
    }

    /// Items per album, taken before the sheet opens: iOS may add the photos before it says so.
    static func sizes() -> [String: Int] {
        Dictionary(PhotoIndex.shared.sharedAlbums.map { ($0.id, $0.members.count) }, uniquingKeysWith: { a, _ in a })
    }

    /// The line under the album's name
    func status(_ id: String) -> String? {
        guard let p = posts[id] else { return nil }
        _ = PhotoIndex.shared.version   // the album's count is read again after each change in Photos
        let n = members(id)
        guard p.pending(n, now: Date()) else { return nil }
        let done = p.arrived(n)
        return done == 0 ? String(localized: "Adding \(p.count) …") : String(localized: "Adding \(done) of \(p.count) …")
    }

    /// `album`: what iOS says it posted to (another one can be picked in its sheet); nil or unknown: the one on screen.
    func posted(_ count: Int, album: String?, shown: String, before: [String: Int]) {
        guard count > 0 else { return }
        let uuid = album.map { String($0.prefix { $0 != "/" }) } ?? ""
        let id = uuid.isEmpty ? shown : PhotoIndex.shared.sharedAlbums.first { $0.localID.hasPrefix(uuid) }?.id ?? shown
        let n = members(id)
        let post = AlbumPost.adding(count, to: posts[id], before: before[id] ?? n, members: n, now: Date())
        posts[id] = post
        PhotoIndex.shared.rebuildSoon()
        Task {
            // forgotten once all are there: a photo deleted later must not bring the line back
            while posts[id] == post, post.pending(members(id), now: Date()) { try? await Task.sleep(for: .seconds(2)) }
            if posts[id] == post { posts[id] = nil }
        }
    }

    private func members(_ id: String) -> Int { PhotoIndex.shared.sharedAlbum(id)?.members.count ?? 0 }
}

extension View {
    /// Pick photos, then Apple's sheet for the iCloud Shared Album `id`. `changed`: its photos are others now.
    func addsToSharedAlbum(_ id: String, isPresented: Binding<Bool>, changed: @escaping () -> Void) -> some View {
        modifier(SharedAlbumPosting(id: id, picking: isPresented, changed: changed))
    }
}

private struct SharedAlbumPosting: ViewModifier {
    let id: String
    @Binding var picking: Bool
    let changed: () -> Void
    @Environment(AppModel.self) private var app
    /// From Apple's picker: its items carry what the sheet needs, and photos only in Drime are not offered.
    @State private var picked: [PhotosPickerItem] = []
    @State private var posting = false
    @State private var before: [String: Int] = [:]
    @State private var members: [String]?

    func body(content: Content) -> some View {
        content
            .photosPicker(isPresented: $picking, selection: $picked, selectionBehavior: .ordered,
                          matching: .any(of: [.images, .videos]), photoLibrary: .shared())
            .modifier(PostingSheet(isPresented: $posting, items: picked, album: AlbumPosts.icloud(id)?.localID, done: done))
            .onChange(of: picking) { _, open in if open { picked = [] } else { post() } }
            .onChange(of: picked) { post() }
            .onAppear { members = AlbumPosts.icloud(id)?.members }
            .onChange(of: PhotoIndex.shared.version) {
                let now = AlbumPosts.icloud(id)?.members
                if now != members { members = now; changed() }
            }
    }

    /// The picker has to be gone before the next sheet can open; its selection arrives before or after that.
    private func post() {
        guard !picking, !picked.isEmpty, !posting else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !picking, !picked.isEmpty, !posting else { return }
            before = AlbumPosts.sizes()
            posting = true
        }
    }

    private func done(_ result: Result<String?, any Error>) {
        let n = picked.count
        posting = false
        picked = []
        switch result {
        case .success(let album):
            Haptics.success()
            AlbumPosts.shared.posted(n, album: album, shown: id, before: before)
        case .failure(let error):
            if (error as? CocoaError)?.code == .userCancelled || error is CancellationError { return }
            Log.note("shared album: not posted (\((error as NSError).domain) \((error as NSError).code))")
            Haptics.error()
            app.toast(String(localized: "Couldn’t add to the shared album: \(error.localizedDescription)"))
        }
    }
}

/// Apple's sheet "Add to Shared Album": iOS 27 has a new name for it, which also tells the album.
private struct PostingSheet: ViewModifier {
    @Binding var isPresented: Bool
    let items: [PhotosPickerItem]
    let album: String?
    let done: (Result<String?, any Error>) -> Void

    func body(content: Content) -> some View {
        #if canImport(MediaIntelligence)   // the SDK of iOS 27
        if #available(iOS 27, *) {
            content.photosSharedAlbumPostingSheet(isPresented: $isPresented, items: items, defaultAlbumIdentifier: album,
                                                  photoLibrary: .shared()) { done($0.map { $0 }) }
        } else { older(content) }
        #else
        older(content)
        #endif
    }

    private func older(_ content: Content) -> some View {
        content.postToPhotosSharedAlbumSheet(isPresented: $isPresented, items: items, photoLibrary: .shared(),
                                             defaultAlbumIdentifier: album) { done($0.map { _ in nil }) }
    }
}
