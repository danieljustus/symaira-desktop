import AppKit
import SwiftUI
import SymDeskCore
import SymairaTheme
import SymairaUpdateCheck

/// Settings ▸ General ▸ Updates: check, skip and install for the app itself.
/// No primary action competes with the page: Install is the one primary
/// button, and only while a release is available and installable. A
/// Homebrew-managed install shows the reason and the brew command instead.
struct DeskUpdatesSection: View {
    @ObservedObject var model: DeskUpdateModel

    var body: some View {
        SymairaFormSection(
            "Updates",
            footer: "An update is installed only when the download matches the checksum published with the release "
                + "and it is signed by the same publisher as this app. "
                + "Nothing is checked until you ask, unless Check on Launch is on."
        ) {
            if let release = availableRelease, let block = model.block(for: release) {
                SymairaNotice(message: block.note, tone: .informative)
                    .padding(.bottom, SymairaSpacing.small)
            }
            if let message = model.installError {
                SymairaNotice(message: message, tone: .critical)
                    .padding(.bottom, SymairaSpacing.small)
            }
            SymairaFormRow("Check on Launch", description: "Looks for a newer Symaira Desktop release on GitHub when the app starts.") {
                Toggle(
                    isOn: Binding(get: { model.autoCheckEnabled }, set: { model.autoCheckEnabled = $0 })
                ) { EmptyView() }
                .toggleStyle(.symairaSwitch)
                .accessibilityLabel("Check on Launch")
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
            }
            SymairaFormDivider()
            SymairaFormRow("Status", description: statusText) {
                actions
            }
            if model.isInstalling, let text = DeskUpdateModel.progressText(for: model.stage) {
                HStack(spacing: SymairaSpacing.small) {
                    ProgressView().controlSize(.small)
                    Text(text).symairaText(.secondary)
                }
                .accessibilityElement(children: .combine)
                .padding(.bottom, SymairaSpacing.small)
            }
        }
    }

    private var availableRelease: ReleaseInfo? {
        if case .available(let release) = model.status { return release }
        return nil
    }

    private var statusText: String {
        if model.isChecking { return "Checking…" }
        if let text = DeskUpdateModel.progressText(for: model.stage), model.isInstalling { return text }
        switch model.status {
        case .unknown: return "Not checked yet."
        case .upToDate: return "Symaira Desktop is up to date."
        case .available(let release): return "Version \(Self.displayVersion(release)) is available."
        case .skipped(let release): return "Version \(Self.displayVersion(release)) was skipped."
        case .installing, .readyToRelaunch: return "Installing…"
        case .error(let message): return "Could not check for updates: \(message)"
        }
    }

    static func displayVersion(_ release: ReleaseInfo) -> String {
        DeskUpdatePolicy.version(fromTag: release.tagName) ?? release.tagName
    }

    @ViewBuilder
    private var actions: some View {
        if model.isInstalling {
            EmptyView()
        } else if case .available(let release) = model.status {
            HStack(spacing: SymairaSpacing.medium) {
                Button("Skip This Version") { model.skip(release) }
                    .symairaButtonStyle(.secondary)
                if model.block(for: release) == nil {
                    Button("Install \(Self.displayVersion(release))") { Task { await model.install(release) } }
                        .symairaButtonStyle(.primary)
                } else {
                    Button("Open Release Page") { NSWorkspace.shared.open(DeskUpdatePolicy.releasePageURL) }
                        .symairaButtonStyle(.secondary)
                }
            }
        } else {
            Button("Check for Updates") { Task { await model.checkForUpdates() } }
                .symairaButtonStyle(.secondary)
                .disabled(model.isChecking)
        }
    }
}

/// Settings ▸ General ▸ About: the app and the two tools it runs, each with
/// the version and JSON schema it reports and its own unavailable state.
struct DeskAboutSection: View {
    @ObservedObject var model: AboutModel

    var body: some View {
        SymairaFormSection(
            "About",
            footer: "Symaira Desktop is the Markdown vault workspace. Its Agents area connects your AI tools "
                + "through symbrain, the portable agent-context layer."
        ) {
            SymairaFormRow("Symaira Desktop") {
                Text(verbatim: AboutModel.appVersion()).symairaText(.body).textSelection(.enabled)
            }
            SymairaFormDivider()
            ToolVersionRow(name: "symdesk", state: model.symdesk)
            SymairaFormDivider()
            ToolVersionRow(name: "symbrain", state: model.symbrain)
            SymairaFormDivider()
            SymairaFormRow("Platform") {
                Text(verbatim: Self.platform).symairaText(.body).textSelection(.enabled)
            }
        }
        .task { await model.refresh() }
    }

    static var platform: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        return "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion) · \(arch)"
    }
}

private struct ToolVersionRow: View {
    let name: String
    let state: ToolVersionState

    var body: some View {
        SymairaFormRow(name, description: caption) {
            switch state {
            case .checking:
                ProgressView().controlSize(.small).accessibilityLabel("Checking \(name)")
            case .available(let info):
                Text(verbatim: info.version).symairaText(.body).textSelection(.enabled)
            case .notChecked:
                SymairaStatusLabel("Not checked", tone: .neutral)
            case .unavailable:
                SymairaStatusLabel("Unavailable", tone: .neutral)
            }
        }
    }

    private var caption: String? {
        switch state {
        case .checking: nil
        case .available(let info): "JSON schema \(info.schemaVersion)"
        case .notChecked(let reason), .unavailable(let reason): reason
        }
    }
}
