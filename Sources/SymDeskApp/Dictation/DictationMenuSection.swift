import AppKit
import SwiftUI
import SymairaTheme

/// Dictation status and switch in the menu bar item.
///
/// Turning dictation off is immediate. Turning it on opens Settings, where the confirmation and
/// the permission flow live: the menu bar item never requests a permission and never enables
/// dictation itself.
struct DictationMenuSection: View {
    @ObservedObject var settings: DictationSettings
    @ObservedObject var service: DictationService
    @Environment(\.openSettings) private var openSettings

    init(host: DictationHost = .shared) {
        settings = host.settings
        service = host.service
    }

    var body: some View {
        VStack(alignment: .leading, spacing: SymairaSpacing.small) {
            HStack {
                Text("Dictation")
                    .symairaText(.subheading)
                Spacer(minLength: SymairaSpacing.small)
                SymairaStatusLabel(
                    DictationStatusText.label(for: service.status),
                    tone: DictationStatusText.tone(for: service.status))
            }
            if settings.isEnabled, service.status == .ready {
                Text(DictationStatusText.hint(hotkey: settings.hotkey))
                    .symairaText(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if settings.isEnabled {
                HStack(spacing: SymairaSpacing.small) {
                    if needsSettings {
                        Button("Open Settings") { showSettings() }
                            .symairaButtonStyle(.secondary)
                    }
                    Button("Turn Off Dictation") { service.setEnabled(false) }
                        .symairaButtonStyle(.secondary)
                }
            } else {
                Button("Enable Dictation…") { showSettings() }
                    .symairaButtonStyle(.secondary)
                    .accessibilityHint("Opens Settings, where you confirm and allow the permissions.")
            }
        }
        .accessibilityElement(children: .contain)
    }

    /// A permission is missing or the model failed: the way forward is in Settings.
    private var needsSettings: Bool {
        switch service.status {
        case .needsMicrophone, .needsAccessibility, .failed: true
        case .off, .preparingModel, .ready: false
        }
    }

    private func showSettings() {
        // Land on the General page, which holds the dictation section.
        UserDefaults.standard.set(DeskSettingsTab.general.rawValue, forKey: "settings.selectedTab")
        NSApp.activate()
        openSettings()
    }
}
