import AppKit
import SwiftUI
import SymairaTheme

/// Dictation status and switch in the menu bar item.
///
/// Turning dictation off is immediate. Turning it on opens Settings, where the confirmation and
/// the permission flow live: the menu bar item never requests a permission and never enables
/// dictation itself. "Try Again" after a failed model load only re-runs the load.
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
                    if isFailed {
                        Button("Try Again") { service.retry() }
                            .symairaButtonStyle(.secondary)
                    } else if needsSettings {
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

    private var isFailed: Bool {
        if case .failed = service.status { true } else { false }
    }

    /// A permission is missing: the way forward is in Settings.
    private var needsSettings: Bool {
        switch service.status {
        case .needsMicrophone, .needsAccessibility: true
        case .off, .preparingModel, .ready, .failed: false
        }
    }

    private func showSettings() {
        // Land on the General page, which holds the dictation section.
        UserDefaults.standard.set(
            DeskSettingsTab.general.rawValue, forKey: DeskPreferenceKey.selectedSettingsTab)
        NSApp.activate()
        openSettings()
    }
}
