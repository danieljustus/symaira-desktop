import AppKit
import SwiftUI
import SymairaTheme

/// Permission gate for recording. Ported from the Meet agent's
/// `PermissionView`. Recording needs Microphone and Screen Recording (system
/// audio); each is requested only when the user presses its button.
struct RecordingPermissionView: View {
    @ObservedObject var recorder: MeetingRecorder

    private static let privacySettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy")

    var body: some View {
        VStack(alignment: .leading, spacing: SymairaSpacing.medium) {
            Text("Permissions Needed")
                .symairaText(.subheading)
            Text(
                "Recording captures system audio and your microphone. macOS asks for each permission only when you press its button."
            )
            .symairaText(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            SymairaFormSection("Permissions") {
                permissionRow(
                    name: "Microphone",
                    authorized: recorder.microphoneAuthorized,
                    action: { await recorder.requestMicrophonePermission() })
                SymairaFormDivider()
                permissionRow(
                    name: "Screen Recording",
                    authorized: recorder.screenRecordingAuthorized,
                    action: { await recorder.requestScreenRecordingPermission() })
            }

            if !recorder.microphoneAuthorized || !recorder.screenRecordingAuthorized {
                Text(
                    "If you already answered, change it in System Settings. macOS may ask you to reopen Symaira Desktop after you allow Screen Recording."
                )
                .symairaText(.caption)
                .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: SymairaSpacing.small) {
                    Button("Open Privacy Settings") {
                        if let url = Self.privacySettingsURL { NSWorkspace.shared.open(url) }
                    }
                    .symairaButtonStyle(.secondary)
                    Button("Check Again") {
                        Task { await recorder.checkPermissions() }
                    }
                    .symairaButtonStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func permissionRow(
        name: String, authorized: Bool, action: @escaping @MainActor () async -> Void
    ) -> some View {
        SymairaFormRow(name) {
            if authorized {
                SymairaStatusLabel("Granted", tone: .positive)
            } else {
                Button("Allow \(name)") {
                    Task { await action() }
                }
                .symairaButtonStyle(.secondary)
            }
        }
    }
}
