import AppKit
import SwiftUI

struct AboutView: View {
    @Environment(\.colorScheme) private var colorScheme
    private let repositoryURL = URL(string: "https://github.com/Monkey0803/xcode-switcher-macos")!

    private var githubMark: NSImage? {
        let name = colorScheme == .dark ? "GitHubMarkWhite" : "GitHubMark"
        guard let url = Bundle.main.url(forResource: name, withExtension: "png") else { return nil }
        return NSImage(contentsOf: url)
    }

    private var version: String {
        let info = Bundle.main.infoDictionary
        let shortVersion = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(shortVersion) (\(build))"
    }

    var body: some View {
        VStack(spacing: 0) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 68, height: 68)

            Text("Xcode Switcher")
                .font(.title3.weight(.semibold))
                .padding(.top, 12)

            Text("版本 \(version)")
                .font(.caption)
                .monospacedDigit()
                .textSelection(.enabled)
                .padding(.top, 6)

            Link(destination: repositoryURL) {
                HStack(spacing: 7) {
                    if let githubMark {
                        Image(nsImage: githubMark)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 17, height: 17)
                            .accessibilityIdentifier("about-github-logo")
                    }
                    Text("GitHub")
                }
                .foregroundStyle(.primary)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("about-github-button")
            .padding(.top, 15)
        }
        .padding(24)
        .frame(width: 320)
        .fixedSize(horizontal: false, vertical: true)
    }
}
