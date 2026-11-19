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

// MARK: - Announcements

/// What VoiceOver hears about the floating panels (A11Y-2). The panels never take focus, so
/// they would otherwise be silent.
struct DictationAnnouncer {
    enum Event: Equatable {
        case recording(DictationRecordingMode)
        case processing
        case notice(String)
        case card(String)
        /// The indicator went away.
        case hidden
        /// The user pressed Esc.
        case cancelRequested
    }

    private var afterProcessing = false
    private var cancelled = false
    private var insertedPending = false

    /// The words to say right now for `event`, if any.
    mutating func announcement(for event: Event) -> String? {
        switch event {
        case .recording(let mode):
            reset()
            return mode == .handsFree ? "Hands-free dictation. Tap the key to finish." : "Listening"
        case .processing:
            reset()
            afterProcessing = true
            return "Transcribing"
        case .notice(let message):
            reset()
            return message
        case .card(let text):
            reset()
            return text
        case .cancelRequested:
            cancelled = true
            insertedPending = false
            return nil
        case .hidden:
            // After transcribing, the indicator goes away both when the text was inserted and
            // just before a notice. Which one it was is known a moment later (`settle`).
            if afterProcessing, !cancelled { insertedPending = true }
            afterProcessing = false
            return nil
        }
    }

    /// Called a moment after `.hidden`: nothing else happened since, so the text went in.
    mutating func settle() -> String? {
        guard insertedPending else { return nil }
        insertedPending = false
        return "Dictation inserted"
    }

    private mutating func reset() {
        afterProcessing = false
        cancelled = false
        insertedPending = false
    }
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
                // ACTION-2: the label changes, the width does not. The hidden "Copied" sets it.
                Button {
                    onCopy()
                    copied = true
                } label: {
                    Text("Copied").hidden().overlay { Text(copied ? "Copied" : "Copy") }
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
    private var announcer = DictationAnnouncer()
    private var settleTask: Task<Void, Never>?

    /// The panels never take focus, so VoiceOver is told what happens (A11Y-2).
    private func announce(_ event: DictationAnnouncer.Event) {
        settleTask?.cancel()
        settleTask = nil
        if let text = announcer.announcement(for: event) { post(text) }
        if event == .hidden {
            settleTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled, let self else { return }
                if let text = self.announcer.settle() { self.post(text) }
            }
        }
    }

    private func post(_ text: String) {
        NSAccessibility.post(
            element: NSApp as Any, notification: .announcementRequested,
            userInfo: [
                .announcement: text,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ])
    }

    /// The user pressed Esc: whatever ends next is a cancel, not an insertion.
    func noteCancelRequested() {
        announce(.cancelRequested)
    }

    func showRecording(_ mode: DictationRecordingMode) {
        noticeTask?.cancel()
        noticeTask = nil
        indicatorModel.kind = .recording(mode)
        presentIndicator()
        announce(.recording(mode))
    }

    func showProcessing() {
        noticeTask?.cancel()
        noticeTask = nil
        indicatorModel.kind = .processing
        presentIndicator()
        announce(.processing)
    }

    func hideIndicator() {
        announce(.hidden)
        guard noticeTask == nil else { return }
        indicatorPanel?.orderOut(nil)
    }

    func showNotice(_ notice: DictationNotice) {
        noticeTask?.cancel()
        indicatorModel.kind = .notice(DictationHints.message(for: notice))
        presentIndicator()
        announce(.notice(DictationHints.message(for: notice)))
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
        panel.setAccessibilityLabel("Dictation result")
        panel.setContentSize(host.fittingSize)
        position(panel, bottomOffset: 80)
        panel.orderFrontRegardless()
        cardPanel = panel
        announce(.card(DictationHints.cardTitle(for: reason)))
    }

    func closeCard() {
        cardPanel?.orderOut(nil)
        cardPanel = nil
    }

    func tearDown() {
        noticeTask?.cancel()
        noticeTask = nil
        settleTask?.cancel()
        settleTask = nil
        announcer = DictationAnnouncer()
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
