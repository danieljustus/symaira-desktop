import AVFoundation
import AppKit
import SwiftUI
import SymDictationCore
import SymairaTheme

/// Words for the dictation status, shared by Settings and the menu bar item.
enum DictationStatusText {
    static func label(for status: DictationService.Status) -> String {
        switch status {
        case .off: "Off"
        case .needsMicrophone: "Microphone permission needed"
        case .preparingModel: "Preparing speech model"
        case .needsAccessibility: "Accessibility permission needed"
        case .ready: "Ready"
        // Short on purpose: cause and next step are in the notice (`failureDetail`).
        case .failed: "Speech model failed"
        }
    }

    static func tone(for status: DictationService.Status) -> SymairaTone {
        switch status {
        case .off: .neutral
        case .needsMicrophone, .needsAccessibility: .warning
        case .preparingModel: .informative
        case .ready: .positive
        case .failed: .critical
        }
    }

    /// Shown once after the Meet agent's settings were carried over and dictation was on there.
    static let migrationHint =
        "Dictation was on in the old Meet agent. Turn it on here to use it in Symaira Desktop."

    /// Cause and next step for a failed model load (STATE-3).
    static func failureDetail(_ message: String) -> String {
        var cause = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if cause.isEmpty { cause = "The speech model could not be prepared" }
        if !cause.hasSuffix(".") { cause += "." }
        return cause + " Check your internet connection and the free space on this Mac, then choose Try Again."
    }

    /// How to start talking, shown while dictation is ready.
    static func hint(hotkey: DictationHotkey) -> String {
        "Hold \(hotkey.title) to speak. Tap it twice for hands-free. Esc cancels."
    }
}

/// The "Dictation" block of the Desktop settings: switch, onboarding status and options.
/// Enabling is the one place that asks for permissions; nothing is requested at launch.
struct DictationSettingsSection: View {
    @ObservedObject var settings: DictationSettings
    @ObservedObject var service: DictationService
    @State private var confirmingEnable = false

    init(host: DictationHost = .shared) {
        settings = host.settings
        service = host.service
    }

    var body: some View {
        SymairaFormSection(
            "Dictation",
            footer: "Hold the key to speak, tap it twice for hands-free, Esc cancels. "
                + "Audio is recorded only while the key is held or hands-free is on. "
                + "There is no history and no audio file on disk. "
                + "Dictation is switched on only here. Key presses that other apps post are ignored, "
                + "but an app with Accessibility access could still fake a real key press, "
                + "so allow Accessibility only for apps you trust."
        ) {
            if settings.migrationHintPending, !settings.isEnabled {
                migrationHint
                SymairaFormDivider()
            }

            SymairaFormRow(
                "Enable dictation",
                description: "Insert spoken text into the active window with a key press. "
                    + "Keeps Symaira Desktop running in the menu bar while it is on."
            ) {
                Toggle(
                    isOn: Binding(
                        get: { settings.isEnabled },
                        set: { newValue in
                            if newValue {
                                confirmingEnable = true
                            } else {
                                service.setEnabled(false)
                            }
                        }
                    )
                ) { EmptyView() }
                .toggleStyle(.symairaSwitch)
                .accessibilityLabel("Enable dictation")
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
            }

            if settings.isEnabled {
                SymairaFormDivider()
                statusRows
                SymairaFormDivider()
                optionRows
            }
        }
        // ACTION-6: one switch is not a sheet. ACTION-3: a consequential action is confirmed
        // with a dialog whose primary button repeats the verb. This is the only place that
        // starts the permission requests.
        .confirmationDialog(
            "Enable Dictation?", isPresented: $confirmingEnable, titleVisibility: .visible
        ) {
            Button("Enable Dictation") { service.setEnabled(true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "Symaira Desktop asks macOS for microphone access and downloads a speech model once. "
                    + "Audio is recorded only while you hold the key, and speech recognition runs on this Mac."
            )
        }
    }

    // MARK: - Carried over from the Meet agent

    private var migrationHint: some View {
        VStack(alignment: .leading, spacing: SymairaSpacing.small) {
            SymairaNotice(
                message: DictationStatusText.migrationHint, tone: .informative,
                onDismiss: { settings.dismissMigrationHint() })
            Button("Turn On Dictation…") { confirmingEnable = true }
                .symairaButtonStyle(.secondary)
        }
    }

    // MARK: - Status and onboarding

    @ViewBuilder
    private var statusRows: some View {
        SymairaFormRow("Status") {
            SymairaStatusLabel(
                DictationStatusText.label(for: service.status),
                tone: DictationStatusText.tone(for: service.status))
        }

        switch service.status {
        case .needsMicrophone:
            SymairaFormDivider()
            SymairaFormRow(
                "Microphone",
                description: "Without microphone access nothing can be recorded."
            ) {
                HStack(spacing: SymairaSpacing.small) {
                    Button("Allow Microphone") { service.requestMicrophone() }
                        .symairaButtonStyle(.primary)
                    Button("Open System Settings") {
                        service.openPrivacySettings(pane: "Privacy_Microphone")
                    }
                    .symairaButtonStyle(.secondary)
                }
            }
        case .needsAccessibility:
            SymairaFormDivider()
            SymairaFormRow(
                "Accessibility",
                description: "Needed to detect the key and to insert text. "
                    + "Until it is allowed, spoken text is not available."
            ) {
                HStack(spacing: SymairaSpacing.small) {
                    Button("Allow Accessibility") { service.requestAccessibility() }
                        .symairaButtonStyle(.primary)
                    Button("Open System Settings") {
                        service.openPrivacySettings(pane: "Privacy_Accessibility")
                    }
                    .symairaButtonStyle(.secondary)
                }
            }
        case .preparingModel(let progress):
            SymairaFormDivider()
            SymairaFormRow(
                "Speech model",
                description: "Downloaded the first time dictation is enabled. This can take a moment."
            ) {
                ProgressView(value: progress)
                    .progressViewStyle(SymairaProgressStyle())
                    .frame(width: 140)
                    .accessibilityLabel("Speech model download progress")
                    .accessibilityValue("\(Int((progress * 100).rounded())) percent")
            }
        case .failed(let message):
            SymairaFormDivider()
            VStack(alignment: .leading, spacing: SymairaSpacing.small) {
                SymairaNotice(
                    title: "Speech Model Failed",
                    message: DictationStatusText.failureDetail(message), tone: .critical)
                Button("Try Again") { service.retry() }
                    .symairaButtonStyle(.secondary)
            }
        case .ready:
            SymairaFormDivider()
            SymairaFormRow("How to use") {
                Text(DictationStatusText.hint(hotkey: settings.hotkey))
                    .symairaText(.caption)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 260, alignment: .trailing)
            }
        case .off:
            EmptyView()
        }
    }

    @ViewBuilder
    private var optionRows: some View {
        SymairaFormRow(
            "Key",
            description: "Set the Globe key to \"Do Nothing\" in the keyboard settings."
        ) {
            SymairaSegmentedControl(
                "Key", selection: $settings.hotkey,
                options: DictationHotkey.allCases.map { (value: $0, label: $0.shortTitle) })
        }

        SymairaFormDivider()

        SymairaFormRow(
            "Speech recognition",
            description: "Parakeet (recommended) runs locally on the Neural Engine. WhisperKit is the fallback."
        ) {
            SymairaSegmentedControl(
                "Speech recognition", selection: $settings.engine,
                options: DictationEngineChoice.allCases.map { (value: $0, label: $0.shortTitle) })
        }

        SymairaFormDivider()

        SymairaFormRow(
            "Always type instead of paste",
            description: "Chrome, Brave, Edge, Arc and Electron apps are always typed into."
        ) {
            Toggle(isOn: $settings.alwaysType) { EmptyView() }
                .toggleStyle(.symairaSwitch)
                .accessibilityLabel("Always type instead of paste")
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
        }

        SymairaFormDivider()

        SymairaFormRow(
            "Vocabulary vault",
            description: vaultDescription
        ) {
            TextField("Override: /path/to/vault", text: $settings.vaultPath)
                .textFieldStyle(.symaira)
                .frame(width: 220)
        }
    }

    private var vaultDescription: String {
        let source =
            settings.effectiveVaultPath().map { "Reading from \($0)." }
            ?? "No vault is active, so there is no vocabulary."
        return "Optional override. Reads .symdesk/dictation/dictionary.md and corrections.md. "
            + "Empty uses the vault open in Desktop. " + source
    }
}
