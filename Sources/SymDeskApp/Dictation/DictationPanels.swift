import AppKit
import SwiftUI
import SymDictationCore
import SymairaTheme

/// A floating panel that never takes focus from the app the user is dictating into.
private final class NonActivatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private func makePanel(interactive: Bool) -> NSPanel {
    let panel = NonActivatingPanel(
        contentRect: .zero,
        styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered,
        defer: true)
    panel.isFloatingPanel = true
    panel.level = .statusBar
    panel.hidesOnDeactivate = false
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.ignoresMouseEvents = !interactive
    panel.becomesKeyOnlyIfNeeded = true
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    return panel
}

// MARK: - Indicator pill

@MainActor
final class DictationIndicatorModel: ObservableObject {
    enum Kind: Equatable {
        case recording(DictationRecordingMode)
        case processing
        case notice(String)
    }
    @Published var kind: Kind = .processing
}

private struct IndicatorPill: View {
    @ObservedObject var model: DictationIndicatorModel

    var body: some View {
        HStack(spacing: SymairaSpacing.small) {
            switch model.kind {
            case .recording(let mode):
                Circle().fill(SymairaTokens.critical).frame(width: 10, height: 10)
                Text(mode == .handsFree ? "Hands-free, tap the key to finish" : "Listening")
            case .processing:
                ProgressView().controlSize(.small)
                Text("Transcribing")
            case .notice(let message):
                Image(symairaIcon: .warning, size: 16)
                    .foregroundStyle(SymairaTokens.warning)
                Text(message).lineLimit(3)
            }
        }
        .symairaText(.callout, respectsForeground: false)
        .foregroundStyle(SymairaTokens.ink)
        .padding(.horizontal, SymairaSpacing.medium)
        .padding(.vertical, SymairaSpacing.small)
        .background(SymairaTokens.raised, in: Capsule())
        .overlay(Capsule().strokeBorder(SymairaTokens.line))
        .fixedSize()
        .padding(SymairaSpacing.xSmall)
    }
}

// MARK: - Card

private struct DictationCardView: View {
    let text: String
    let reason: CardReason
    let onCopy: () -> Void
    let onClose: () -> Void
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: SymairaSpacing.small) {
            Text(DictationHints.cardTitle(for: reason))
                .symairaText(.callout)
            ScrollView {
                Text(text)
                    .symairaText(.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 140)
            HStack {
                Button(copied ? "Copied" : "Copy") {
                    onCopy()
                    copied = true
                }
                .symairaButtonStyle(.primary)
                Button("Close", action: onClose)
                    .symairaButtonStyle(.secondary)
            }
        }
        .symairaCard(padding: SymairaSpacing.medium)
        .frame(width: 380)
        .padding(SymairaSpacing.xSmall)
    }
}

/// User-facing texts for situations where text is held back.
enum DictationHints {
    static func cardTitle(for reason: CardReason) -> String {
        switch reason {
        case .secureInput:
            "Secure input is active (for example a password field). The text was neither inserted nor copied to the clipboard."
        case .accessibilityMissing:
            "Inserting needs Accessibility access. The text stays available here."
        case .noTextField:
            "No text field is active. The text stays available here."
        case .documentChanged:
            "The window changed, so nothing was inserted. The text stays available here."
        case .insertFailed:
            "Inserting did not work. The text stays available here."
        }
    }

    static func message(for notice: DictationNotice) -> String {
        switch notice {
        case .microphoneUnavailable(let reason): reason
        case .transcriptionFailed: "Speech recognition failed."
        case .nothingHeard: "Nothing was recognised."
        }
    }
}

// MARK: - Presenter

@MainActor
final class DictationPanelPresenter: DictationPresenter {
    private let indicatorModel = DictationIndicatorModel()
    private var indicatorPanel: NSPanel?
    private var cardPanel: NSPanel?
    private var noticeTask: Task<Void, Never>?

    func showRecording(_ mode: DictationRecordingMode) {
        noticeTask?.cancel()
        noticeTask = nil
        indicatorModel.kind = .recording(mode)
        presentIndicator()
    }

    func showProcessing() {
        noticeTask?.cancel()
        noticeTask = nil
        indicatorModel.kind = .processing
        presentIndicator()
    }

    func hideIndicator() {
        guard noticeTask == nil else { return }
        indicatorPanel?.orderOut(nil)
    }

    func showNotice(_ notice: DictationNotice) {
        noticeTask?.cancel()
        indicatorModel.kind = .notice(DictationHints.message(for: notice))
        presentIndicator()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.noticeTask = nil
            self.indicatorPanel?.orderOut(nil)
        }
    }

    func showCard(text: String, reason: CardReason) {
        closeCard()
        let panel = makePanel(interactive: true)
        let view = DictationCardView(
            text: text, reason: reason,
            onCopy: {
                // The user pressed Copy on a card that holds their own dictated text.
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            },
            onClose: { [weak self] in self?.closeCard() })
        let host = NSHostingView(rootView: view)
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        position(panel, bottomOffset: 80)
        panel.orderFrontRegardless()
        cardPanel = panel
    }

    func closeCard() {
        cardPanel?.orderOut(nil)
        cardPanel = nil
    }

    func tearDown() {
        noticeTask?.cancel()
        noticeTask = nil
        indicatorPanel?.orderOut(nil)
        closeCard()
    }

    private func presentIndicator() {
        let panel: NSPanel
        if let existing = indicatorPanel {
            panel = existing
        } else {
            panel = makePanel(interactive: false)
            panel.contentView = NSHostingView(rootView: IndicatorPill(model: indicatorModel))
            indicatorPanel = panel
        }
        if let host = panel.contentView as? NSHostingView<IndicatorPill> {
            panel.setContentSize(host.fittingSize)
        }
        position(panel, bottomOffset: 28)
        panel.orderFrontRegardless()
    }

    /// Bottom center of the screen that holds the focused window.
    private func position(_ panel: NSPanel, bottomOffset: CGFloat) {
        let screen = NSScreen.main ?? NSScreen.screens.first
        guard let frame = screen?.visibleFrame else { return }
        let size = panel.frame.size
        panel.setFrameOrigin(
            NSPoint(x: frame.midX - size.width / 2, y: frame.minY + bottomOffset))
    }
}
