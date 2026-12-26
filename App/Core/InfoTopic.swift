import SwiftUI

/// What a setting does, in a few short points. One case per ⓘ in the settings.
enum InfoTopic: String, CaseIterable, Identifiable {
    case backup, backupFolder, continueInBackground, notifications, activity
    case drimeStorage, clips, optimize, freeUp, previews, restore
    case search, people, startOver
    case assistants, onThisPhone, ownServer, allowChanges, sharePeople, shareLocations, shareOriginals, photoEditing
    case autoplay, original, log
    var id: String { rawValue }

    struct Point: Hashable { let symbol: String; let text: String
        init(_ symbol: String, _ text: String) { self.symbol = symbol; self.text = text }
    }

    var title: String {
        switch self {
        case .backup: "Back Up Photos"
        case .backupFolder: "Sort into Folders"
        case .continueInBackground: "Continue in Background"
        case .notifications: "Notifications"
        case .activity: "Recent Activity"
        case .drimeStorage: "Drime Storage"
        case .clips: "Live Photo Clips"
        case .optimize: "Optimize iPhone Storage"
        case .freeUp: "Free Up Space"
        case .previews: "Offline Previews"
        case .restore: "Restore Originals"
        case .search: "Search in Photos"
        case .people: "People"
        case .startOver: "Start People Over"
        case .assistants: "AI Assistants"
        case .onThisPhone: "On This iPhone"
        case .ownServer: "Your Own Cloudflare"
        case .allowChanges: "Allow Changes"
        case .sharePeople: "Share People"
        case .shareLocations: "Share Locations"
        case .shareOriginals: "Share Originals"
        case .photoEditing: "AI Photo Editing"
        case .autoplay: "Autoplay Videos & Live Photos"
        case .original: "Always Show Original (HDR)"
        case .log: "Log"
        }
    }

    var points: [Point] {
        switch self {
        case .backup: [
            Point("icloud.and.arrow.up", "Copies every photo and video to your Drime in full quality."),
            Point("iphone", "Nothing is removed from this iPhone."),
            Point("moon.zzz", "Runs by itself while the app is open, and at night when iOS allows it.")]
        case .backupFolder: [
            Point("rectangle.stack", "By Album makes one folder per album. Photos in no album go next to them."),
            Point("calendar", "By Month makes folders like 2026/09, as “Organize by month” in Drime’s app does."),
            Point("folder", "This counts for new photos. What is in Drime already stays where it is and in your library.")]
        case .continueInBackground: [
            Point("lock.iphone", "The check for new photos and the backup go on after you leave the app. iOS shows the progress on the Lock Screen, where you can stop it."),
            Point("battery.25percent", "Low Power Mode pauses it."),
            Point("xmark.app", "Swiping the app away in the app switcher stops everything until you open it again.")]
        case .notifications: [
            Point("checkmark.circle", "Tells you when a long backup is finished."),
            Point("exclamationmark.circle", "Tells you when it has stopped or needs your OK."),
            Point("bell.slash", "Nothing else is sent.")]
        case .activity: [
            Point("clock.arrow.circlepath", "Shows when iOS let the app work while it was closed, and what came of it."),
            Point("questionmark.circle", "iOS decides when that is. Apps you open often get more time.")]
        case .drimeStorage: [
            Point("photo", "Photos is what your photos and videos take in Drime."),
            Point("folder", "Other is everything else you keep there.")]
        case .clips: [
            Point("livephoto", "The moving parts of Live Photos whose photo isn’t in your library."),
            Point("trash", "Look through them and delete what you don’t need. Nothing happens to them by itself.")]
        case .optimize: [
            Point("checkmark.icloud", "Finds photos whose original is safe in Drime, checked byte for byte."),
            Point("hand.raised", "Asks you before anything is removed."),
            Point("photo.on.rectangle", "A small copy takes the original’s place in Photos, so other apps still see it. The original loads from Drime when you need it."),
            Point("icloud", "With iCloud Photos on, removing also applies to your other Apple devices.")]
        case .freeUp: [
            Point("calendar", "Does the same right away, for photos older than you choose."),
            Point("hand.raised", "You see how much it is and confirm before anything is removed."),
            Point("trash", "Removed items stay in Recently Deleted for 30 days.")]
        case .previews: [
            Point("wifi.slash", "Keeps small pictures of photos that are only in Drime, so you can browse without a connection."),
            Point("wand.and.sparkles", "The app loads them and keeps them small by itself.")]
        case .restore: [
            Point("arrow.down.circle", "Brings back every original this app moved out of Photos, if you want to leave the app or change phones."),
            Point("checkmark.circle", "Each one is compared with Drime before its small copy goes."),
            Point("eye.slash", "Hidden photos go into Apple’s Hidden album."),
            Point("icloud", "Nothing is deleted in Drime.")]
        case .search: [
            Point("text.magnifyingglass", "Finds things, places, pets and text in your photos."),
            Point("lock.iphone", "Your photos are looked at on this iPhone only. A copy of the results goes to your Drime, for your other devices."),
            Point("bolt", "The whole library is done while the iPhone is charging, recent photos at any time.")]
        case .people: [
            Point("person.crop.rectangle.stack", "Puts photos of the same person together, on this iPhone only."),
            Point("eye.slash", "Hidden photos are left out.")]
        case .startOver: [
            Point("arrow.counterclockwise", "Finds and groups all faces again from the beginning."),
            Point("exclamationmark.triangle", "Names, merged people and corrections are removed."),
            Point("photo", "Your photos stay as they are.")]
        case .assistants: [
            Point("bubble.left.and.text.bubble.right", "Lets Claude and other assistants look through your library when you ask them to."),
            Point("eye.slash", "Hidden and deleted photos are never visible to them."),
            Point("building.2", "What an assistant reads goes to the company that runs it."),
            Point("trash.slash", "They can only suggest deleting something. You decide.")]
        case .onThisPhone: [
            Point("wifi", "For a computer in the same Wi-Fi."),
            Point("iphone.radiowaves.left.and.right", "Works while this app is on screen."),
            Point("lock.open", "Not encrypted: only use it in a Wi-Fi you trust.")]
        case .ownServer: [
            Point("cloud", "A small server in your own Cloudflare account; the free plan is enough."),
            Point("moon", "Works also while your iPhone is off."),
            Point("person.badge.key", "It belongs to you. Nobody else has access.")]
        case .allowChanges: [
            Point("rectangle.stack.badge.plus", "Make albums, set favorites and write captions."),
            Point("arrow.uturn.backward", "You can undo each change under Activity."),
            Point("trash.slash", "Deleting is only ever a suggestion.")]
        case .sharePeople: [
            Point("person.2", "Assistants see who is in your photos, with the names you gave."),
            Point("person.crop.circle.badge.plus", "With Allow Changes they can also name, merge and hide people."),
            Point("number", "They see how alike faces are only as numbers from this iPhone.")]
        case .shareLocations: [
            Point("mappin.and.ellipse", "Assistants see where your photos were taken."),
            Point("magnifyingglass", "Needed for questions like “my photos from Rome”.")]
        case .shareOriginals: [
            Point("arrow.down.circle", "Assistants can download the files, for example for a project."),
            Point("timer", "A download link works for 15 minutes, for anyone who has it."),
            Point("mappin", "Files can contain the place where they were taken. Through your Cloudflare server they always do.")]
        case .photoEditing: [
            Point("iphone", "Clean Up works on this iPhone, without a key."),
            Point("wand.and.sparkles", "With a key from Google, OpenAI or OpenRouter, or a server of your own, you can also describe changes, extend a photo and reframe it."),
            Point("photo", "The service gets the part you mark, or the whole photo if you mark nothing. A company bills your account there."),
            Point("key", "The key stays on this iPhone.")]
        case .autoplay: [
            Point("play.circle", "Videos and Live Photos move by themselves when you open them."),
            Point("hand.tap", "When it is off, you start them yourself.")]
        case .original: [
            Point("sun.max", "Shows photos on this iPhone in full quality and HDR brightness as soon as you open them."),
            Point("plus.magnifyingglass", "When it is off, that happens only when you zoom in.")]
        case .log: [
            Point("waveform.path.ecg", "The app notes on this iPhone what it does and what goes wrong."),
            Point("eye.slash", "No photos, names, places or passwords are in it."),
            Point("paperplane", "Something doesn’t work? Share it to hello@saurabhbansal.dev with a line about what happened.")]
        }
    }
}

/// ⓘ next to a setting: what it does, in points, in a small bubble.
struct InfoButton: View {
    let topic: InfoTopic
    @State private var shown = false

    var body: some View {
        Button { shown = true } label: {
            Image(systemName: "info.circle").font(.body).foregroundStyle(Color.accentColor)
                .frame(width: 32, height: 32).contentShape(.rect)
        }
        .buttonStyle(.borderless)
        .padding(.vertical, -6)
        .accessibilityLabel("About \(L(topic.title))")
        .accessibilityIdentifier("info.\(topic.rawValue)")
        .popover(isPresented: $shown) {
            ViewThatFits(in: .vertical) {
                explanation.fixedSize(horizontal: false, vertical: true)
                ScrollView { explanation }.scrollBounceBehavior(.basedOnSize)
            }
            .frame(idealWidth: 320, maxWidth: 360)
            .presentationCompactAdaptation(.popover)
        }
    }

    private var explanation: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: L(topic.title)).font(.headline)
            ForEach(topic.points, id: \.self) { p in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Image(systemName: UIDevice.current.userInterfaceIdiom == .pad ? p.symbol.replacing("iphone", with: "ipad") : p.symbol).font(.subheadline).foregroundStyle(Color.accentColor).frame(width: 22)
                        .accessibilityHidden(true)
                    Text(verbatim: L(p.text)).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("info.text")
    }
}

/// A name with its ⓘ: the left side of a row
struct InfoLabel: View {
    let title: String
    let topic: InfoTopic
    var detail: String?

    var body: some View {
        HStack(spacing: 2) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: L(title))
                if let detail { Text(verbatim: detail).font(.footnote).foregroundStyle(.secondary).monospacedDigit() }
            }
            InfoButton(topic: topic)
        }
    }
}

/// A switch with an ⓘ behind its name. The switch stands for itself, so that a tap on the ⓘ can't turn it.
struct InfoToggle: View {
    let title: String
    let topic: InfoTopic
    var detail: String?
    let id: String
    @Binding var isOn: Bool

    var body: some View {
        HStack {
            InfoLabel(title: title, topic: topic, detail: detail)
            Spacer(minLength: 8)
            Toggle(title, isOn: $isOn).labelsHidden().accessibilityIdentifier(id)
        }
    }
}
