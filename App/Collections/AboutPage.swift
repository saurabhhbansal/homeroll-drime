import SwiftUI

/// Everything about the app itself, behind the last row of the menu: version, what is new, the log, who made it.
struct AboutPage: View {
    @State private var update = UpdateCheck.shared
    @State private var log: URL?

    var body: some View {
        List {
            Section { header }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)

            Section {
                NavigationLink("What’s New") { WhatsNewPage() }.accessibilityIdentifier("account.news")
                HStack {
                    if let log {
                        ShareLink(item: log, preview: SharePreview("Fotos Log")) { Text("Share Log") }
                            .buttonStyle(.borderless).accessibilityIdentifier("account.log")
                    } else { Text("Share Log").foregroundStyle(.secondary) }
                    InfoButton(topic: .log)
                    Spacer(minLength: 0)
                }
                if let u = AgentConfig.url(AppInfo.author) {
                    Link(destination: u) { LabeledContent("Developer") { Text(verbatim: "Saurabh Bansal").foregroundStyle(Color.secondary) } }
                        .foregroundStyle(Color.primary)
                        .accessibilityIdentifier("about.author")
                }
            } footer: {
                Text("Free and open source (GPL-3.0). Inspired by HomeRoll, and built on parts of its code. Not affiliated with Apple or Drime.")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("About Fotos").navigationBarTitleDisplayMode(.inline)
        .onAppear { update.check() }
        .task { log = await ProblemReport.make() }
    }

    /// Laid out like the head of the menu (`AccountSheet.header`): the picture 90 pt, the name 28 pt bold, below it what is smaller
    private var header: some View {
        VStack(spacing: 0) {
            Image("FotosIcon").resizable().scaledToFit().frame(width: 90, height: 90).accessibilityHidden(true)
            Text(verbatim: "Fotos").font(.system(size: 28, weight: .bold)).padding(.top, 14)
            Group {
                if let newer = update.newer {
                    Text(verbatim: "Version \(AppInfo.version) – \(newer.name) is available").foregroundStyle(.red)
                } else {
                    Text(verbatim: "Version \(AppInfo.version) (\(AppInfo.build))").foregroundStyle(.secondary)
                }
            }
            .font(.subheadline).padding(.top, 5)
            GlassEffectContainer(spacing: 12) {
                HStack(spacing: 12) {
                    glass("Support", AgentConfig.donate, "settings.support") {
                        Image(systemName: "heart.fill").foregroundStyle(Self.green)
                    }
                    glass("GitHub", AppInfo.repo, "about.star") {
                        Image("GitHubMark").resizable().scaledToFit().frame(width: 20, height: 20)
                    }
                    .accessibilityLabel("Star on GitHub")
                }
            }
            .frame(maxWidth: 420)
            .padding(.top, 20)
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 8)
    }

    /// The green of the heart on the website, there also in two shades: #1A8A34 on white, #58D271 on black
    private static let green = Color(uiColor: UIColor { t in
        t.userInterfaceStyle == .dark ? UIColor(red: 88 / 255, green: 210 / 255, blue: 113 / 255, alpha: 1)
                                      : UIColor(red: 26 / 255, green: 138 / 255, blue: 52 / 255, alpha: 1)
    })

    /// One of the two buttons in a row, in the system's glass
    @ViewBuilder private func glass(_ title: LocalizedStringKey, _ address: String, _ id: String, @ViewBuilder icon: () -> some View) -> some View {
        if let u = AgentConfig.url(address) {
            Link(destination: u) {
                Label { Text(title) } icon: { icon() }
                    .font(.headline).foregroundStyle(Color.primary).lineLimit(1)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass).buttonBorderShape(.capsule).controlSize(.large)
            .accessibilityIdentifier(id)
        }
    }
}
