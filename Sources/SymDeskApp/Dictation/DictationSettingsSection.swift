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
        case .failed(let message): message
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
                + "Dictation is only ever started here, never by an agent or another app."
        ) {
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
        .sheet(isPresented: $confirmingEnable) {
            DictationEnableSheet(
                onCancel: { confirmingEnable = false },
                onConfirm: {
                    confirmingEnable = false
                    service.setEnabled(true)
                })
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) {
            _ in service.recheck()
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
                    .frame(width: 140)
                    .accessibilityLabel("Speech model download progress")
            }
        case .ready:
            SymairaFormDivider()
            SymairaFormRow("How to use") {
                Text(DictationStatusText.hint(hotkey: settings.hotkey))
                    .symairaText(.caption)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 260, alignment: .trailing)
            }
        case .off, .failed:
            EmptyView()
        }
    }

    @ViewBuilder
    private var optionRows: some View {
        SymairaFormRow(
            "Key",
            description: "Set the Globe key to \"Do Nothing\" in the keyboard settings."
        ) {
            Picker("Key", selection: $settings.hotkey) {
                ForEach(DictationHotkey.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .frame(width: 180)
        }

        SymairaFormDivider()

        SymairaFormRow("Speech recognition", description: "Parakeet runs locally on the Neural Engine.") {
            Picker("Speech recognition", selection: $settings.engine) {
                ForEach(DictationEngineChoice.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .frame(width: 220)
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

/// What the user agrees to before dictation is switched on.
struct DictationEnableSheet: View {
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        SymairaSheetScaffold(
            title: "Enable Dictation",
            dismiss: onCancel,
            primaryTitle: "Enable",
            primary: onConfirm
        ) {
            Text(
                "Symaira Desktop asks macOS for microphone access now. "
                    + "Accessibility access, which is needed to detect the key and insert text, "
                    + "is granted in System Settings afterwards."
            )
            .symairaText(.body)
            Text(
                "Audio is recorded only while you hold the key or have hands-free on. "
                    + "Speech recognition runs on this Mac. "
                    + "The first time, the speech model is downloaded."
            )
            .symairaText(.secondary)
        }
        .frame(width: 420, height: 300)
    }
}
