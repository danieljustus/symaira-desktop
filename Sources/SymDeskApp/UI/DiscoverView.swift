import SwiftUI
import SymairaTheme
import SymDeskCore

// MARK: - Discover Card Model

struct DiscoverCard: Identifiable {
    let id: String
    let group: Group
    let title: String
    let description: String
    let icon: SymairaIcon
    let actionLabel: String
    let action: CardAction

    enum Group: String, CaseIterable, Identifiable {
        case findSearch = "Find & search"
        case captureAutomatic = "Capture automatically"
        case automateAgents = "Automate & agents"
        case ownYourData = "Own your data"

        var id: String { rawValue }
    }

    enum CardAction: Sendable {
        case openPanel
        case revealFolder
        case copyCommand(String)
        case openDocs(URL)
        case noop
    }
}

// MARK: - DiscoverView

struct DiscoverView: View {
    @EnvironmentObject var core: DeskCore
    @Environment(\.openURL) private var openURL

    var onNavigateToTools: (() -> Void)? = nil

    @AppStorage("discoverExploredIDs") private var exploredIDsRaw: String = "[]"

    @State private var exploredIDs: Set<String> = []
    @State private var doctorReport: DoctorReport?
    @State private var memoryStatus: MemoryStatus?
    @State private var isLoadingDoctor = true

    private var allCards: [DiscoverCard] {
        DiscoverCardCatalog.allCards(doctorReport: doctorReport, memoryStatus: memoryStatus)
    }

    private var totalCards: Int { allCards.count }
    private var exploredCount: Int {
        allCards.filter { exploredIDs.contains($0.id) }.count
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                headerSection

                if isLoadingDoctor {
                    SymairaLoadingState("Checking installed tools…")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                } else {
                    ForEach(DiscoverCard.Group.allCases) { group in
                        let cards = allCards.filter { $0.group == group }
                        if !cards.isEmpty {
                            groupSection(group: group, cards: cards)
                        }
                    }
                }
            }
            .padding(28)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("Discover")
        .onAppear {
            exploredIDs = Self.loadExploredIDs(from: exploredIDsRaw)
        }
        .onChange(of: exploredIDs) { newValue in
            Self.saveExploredIDs(newValue, to: &exploredIDsRaw)
        }
        .task {
            await loadDoctor()
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("SymDesk Capabilities")
                .symairaText(.title)

            Text("Explore what your vault can do. Mark each capability as explored to track your progress.")
                .symairaText(.secondary)

            if !isLoadingDoctor {
                ProgressView(value: Double(exploredCount), total: Double(max(totalCards, 1))) {
                    Text("\(exploredCount) of \(totalCards) explored")
                        .symairaText(.secondary)
                        .monospacedDigit()
                }
                .progressViewStyle(SymairaProgressStyle())
                .frame(maxWidth: 320)
                .padding(.top, 4)
            }
        }
    }

    // MARK: - Group Section

    private func groupSection(group: DiscoverCard.Group, cards: [DiscoverCard]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(group.rawValue)
                .symairaText(.subheading)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 260, maximum: 400), spacing: 14)], spacing: 14) {
                ForEach(cards) { card in
                    DiscoverCardView(
                        card: card,
                        isExplored: exploredIDs.contains(card.id)
                    ) {
                        markExplored(card.id)
                        performAction(card.action)
                    }
                }
            }
        }
    }

    // MARK: - Actions

    private func markExplored(_ id: String) {
        exploredIDs.insert(id)
    }

    private static func loadExploredIDs(from raw: String) -> Set<String> {
        guard let data = raw.data(using: .utf8),
              let ids = try? JSONDecoder().decode(Set<String>.self, from: data) else {
            return []
        }
        return ids
    }

    private static func saveExploredIDs(_ ids: Set<String>, to raw: inout String) {
        if let data = try? JSONEncoder().encode(ids),
           let str = String(data: data, encoding: .utf8) {
            raw = str
        }
    }

    private func performAction(_ action: DiscoverCard.CardAction) {
        switch action {
        case .openPanel:
            openDocumentsFolder()
        case .revealFolder:
            revealVaultFolder()
        case .copyCommand(let cmd):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(cmd, forType: .string)
        case .openDocs(let url):
            if let tools = onNavigateToTools, isToolInstallURL(url) {
                tools()
            } else {
                openURL(url)
            }
        case .noop:
            break
        }
    }

    private func openDocumentsFolder() {
        if let vaultPath = core.vaultPath {
            let url = URL(fileURLWithPath: vaultPath)
            NSWorkspace.shared.open(url)
        }
    }

    private func revealVaultFolder() {
        if let vaultPath = core.vaultPath {
            let url = URL(fileURLWithPath: vaultPath)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    private func loadDoctor() async {
        isLoadingDoctor = true
        do {
            doctorReport = try await core.getDoctorReport()
        } catch {
            doctorReport = nil
        }
        // A `symdesk` that predates `memory status` fails here; the card then
        // says the state is unknown instead of guessing.
        memoryStatus = try? await core.memoryStatus()
        isLoadingDoctor = false
    }
    
    private func isToolInstallURL(_ url: URL) -> Bool {
        let str = url.absoluteString
        return str.contains("symaira-seek") || str.contains("symaira-ingest")
    }
}

// MARK: - Card View

private struct DiscoverCardView: View {
    let card: DiscoverCard
    let isExplored: Bool
    let onExplore: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                SymairaIconView(card.icon, size: 24)
                    .foregroundStyle(isExplored ? SymairaTokens.ink3 : SymairaTokens.ink2)
                    .frame(width: 28, height: 28)

                VStack(alignment: .leading, spacing: 3) {
                    Text(card.title)
                        .symairaText(.bodyEmphasized)
                    Text(card.description)
                        .symairaText(.secondary)
                        .lineLimit(6)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer()

                if isExplored {
                    SymairaIconView(.success, size: 20)
                        .foregroundStyle(SymairaTokens.positive)
                        .accessibilityLabel("Explored")
                }
            }

            Divider()
                .overlay(SymairaTokens.line)

            HStack {
                Spacer()
                Button(action: onExplore) {
                    Text(isExplored ? "Visited" : card.actionLabel)
                }
                .symairaButtonStyle(.secondary)
                .disabled(isExplored)
            }
        }
        .symairaCard(padding: SymairaSpacing.medium + 2)
    }
}

// MARK: - Card Catalog

enum DiscoverCardCatalog {
    static func allCards(doctorReport: DoctorReport?, memoryStatus: MemoryStatus?) -> [DiscoverCard] {
        var cards: [DiscoverCard] = []

        // ── Find & search ──────────────────────────────────
        cards.append(DiscoverCard(
            id: "doc-grid",
            group: .findSearch,
            title: "Document Grid",
            description: "Browse your entire vault as a visual grid of document cards. Sort by date, status, or type — like a paperless dashboard.",
            icon: .dashboard,
            actionLabel: "Open Grid",
            action: .openPanel
        ))

        cards.append(DiscoverCard(
            id: "fulltext-search",
            group: .findSearch,
            title: "Full-Text Search",
            description: "Instantly search every note and document in your vault. Results show snippets so you can judge relevance before opening.",
            icon: .search,
            actionLabel: "Try Search",
            action: .openPanel
        ))

        cards.append(DiscoverCard(
            id: "backlinks",
            group: .findSearch,
            title: "Backlinks",
            description: "Every note shows which other notes reference it. Discover connections you didn't know existed across your vault.",
            icon: .branch,
            actionLabel: "View Notes",
            action: .openPanel
        ))

        cards.append(DiscoverCard(
            id: "graph",
            group: .findSearch,
            title: "Link Graph",
            description: "Visualize your vault as an interactive graph. See clusters, orphan notes, and the structure of your knowledge.",
            icon: .network,
            actionLabel: "Open Graph",
            action: .openPanel
        ))

        // ── Capture automatically ───────────────────────────
        cards.append(DiscoverCard(
            id: "watch-folder",
            group: .captureAutomatic,
            title: "Watch Folder",
            description: "SymDesk watches your vault and automatically detects file changes. New notes appear instantly — no manual refresh.",
            icon: .visible,
            actionLabel: "Reveal Vault",
            action: .revealFolder
        ))

        cards.append(DiscoverCard(
            id: "drag-drop-ingest",
            group: .captureAutomatic,
            title: "Drag & Drop Ingest",
            description: "Drop any PDF, image, or file onto the app window. It gets copied into your inbox and indexed automatically.",
            icon: .download,
            actionLabel: "Open Inbox",
            action: .openPanel
        ))

        cards.append(DiscoverCard(
            id: "pdf-viewer",
            group: .captureAutomatic,
            title: "PDF Viewer",
            description: "View PDFs inline without leaving the app. Preview scanned documents and receipts side-by-side with your notes.",
            icon: .document,
            actionLabel: "Open Docs",
            action: .openPanel
        ))

        // ── Automate & agents ──────────────────────────────
        cards.append(DiscoverCard(
            id: "cli",
            group: .automateAgents,
            title: "CLI Access",
            description: "Run `symdesk` from Terminal to index, search, create notes, or query your vault. Every feature is scriptable.",
            icon: .terminal,
            actionLabel: "Copy Command",
            action: .copyCommand("symdesk --help")
        ))

        cards.append(DiscoverCard(
            id: "mcp-server",
            group: .automateAgents,
            title: "MCP Server",
            description: "Connect any AI agent (Claude, GPT, Codex) to your vault via the Model Context Protocol. Agents can search, read, and create notes.",
            icon: .cpu,
            actionLabel: "Copy Command",
            action: .copyCommand("symdesk mcp")
        ))

        cards.append(DiscoverCard(
            id: "ai-ask",
            group: .automateAgents,
            title: "AI-Powered Answers",
            description: "Ask natural-language questions about your vault. SymDesk searches relevant documents and generates grounded answers using local LLMs.",
            icon: .ai,
            actionLabel: "Copy Command",
            action: .copyCommand("symdesk ask \"your question\"")
        ))

        // ── Own your data ──────────────────────────────────
        cards.append(DiscoverCard(
            id: "open-format",
            group: .ownYourData,
            title: "Open Format",
            description: "Your vault is plain Markdown files with YAML frontmatter. No proprietary format, no lock-in — just files you can open anywhere.",
            icon: .document,
            actionLabel: "Reveal Vault",
            action: .revealFolder
        ))

        cards.append(DiscoverCard(
            id: "local-first",
            group: .ownYourData,
            title: "Local-First Storage",
            description: "Everything lives on your Mac. The SQLite sidecar index, your notes, your documents — no cloud dependency required.",
            icon: .storage,
            actionLabel: "Reveal Vault",
            action: .revealFolder
        ))

        cards.append(DiscoverCard(
            id: "icloud-sync",
            group: .ownYourData,
            title: "iCloud Sync",
            description: "Store your vault in iCloud Drive and it syncs automatically across all your Macs. SymDesk handles conflicts gracefully.",
            icon: .cloud,
            actionLabel: "Open Docs",
            action: .openDocs(URL(string: "https://github.com/danieljustus/symaira-desktop") ?? URL(string: "https://apple.com")!)
        ))

        // ── Composition / upgrade cards (reflect live doctor status) ──
        if doctorReport != nil {
            // Hybrid search ships inside SymDesk since the repo
            // consolidation, so this card describes a built-in capability
            // rather than something to install.
            cards.append(DiscoverCard(
                id: "compose-search",
                group: .findSearch,
                title: "Hybrid Search",
                description: "Keyword and vector search across your vault is built into SymDesk — nothing to install.",
                icon: .verified,
                actionLabel: "Built in",
                action: .noop
            ))
        }

        // Memory is Brain's memory library inside `symdesk` (plan P4); it does
        // not depend on the doctor report or on a separate program.
        cards.append(memoryCard(for: memoryStatus))

        return cards
    }

    /// The memory card for `status`. `nil` is "not read": a `symdesk` that
    /// predates `memory status`, or the call failed. Nothing here links to the
    /// retired `symmemory` repository or tap. Each memory state has its own
    /// words and next step (GUIDELINES COPY-5): what happened, then what to do.
    static func memoryCard(for status: MemoryStatus?) -> DiscoverCard {
        let brain = URL(string: "https://github.com/danieljustus/symaira-brain") ?? URL(string: "https://apple.com")!
        let statusCommand = "symdesk memory status"
        func card(
            _ description: String, icon: SymairaIcon, label: String,
            action: DiscoverCard.CardAction = .noop
        ) -> DiscoverCard {
            DiscoverCard(
                id: "memory",
                group: .automateAgents,
                title: "Memory (RAG/Graph)",
                description: description,
                icon: icon,
                actionLabel: label,
                action: action
            )
        }
        guard let status else {
            return card(
                "The memory state could not be read from this symdesk. Update SymDesk to see it.",
                icon: .help, label: "Unknown"
            )
        }
        switch status.kind {
        case .embedded:
            return card(
                "Brain's memory is built into SymDesk and your Brain memory database is in use — nothing to install.",
                icon: .verified, label: "Built In"
            )
        case .embeddedWillUpdate:
            return card(
                "Brain's memory is built into SymDesk. Your Brain memory database is from an older Brain; SymDesk updates it the first time memory is used. Nothing to do.",
                icon: .verified, label: "Updates on First Use"
            )
        case .embeddedSelected:
            return card(
                "SYMDESK_MEMORY is set to embedded, so SymDesk uses Brain's built-in memory and your Brain memory database. Unset it to let SymDesk choose automatically.",
                icon: .verified, label: "Built In"
            )
        case .embeddedSelectedNoDatabase:
            return card(
                "SYMDESK_MEMORY is set to embedded, but Brain has not created a memory database yet. The first memory SymDesk saves creates it; until then memory is empty.",
                icon: .help, label: "Not Created Yet"
            )
        case .process:
            return card(
                "Memory is served by the legacy symmemory program on your PATH. Brain's built-in memory takes over once Brain has created a memory.",
                icon: .verified, label: "Active"
            )
        case .processOnly:
            return card(
                "Memory is served by the legacy symmemory program on your PATH. This SymDesk build has no built-in Brain memory; install the standard SymDesk build to use it.",
                icon: .verified, label: "Active"
            )
        case .processSelected:
            return card(
                "SYMDESK_MEMORY is set to process, so memory is served by the legacy symmemory program and Brain's built-in memory stays off. Unset it to let SymDesk choose automatically.",
                icon: .verified, label: "Active"
            )
        case .processNeedsUpdate:
            return card(
                "Your Brain memory was written by a newer Brain than this SymDesk understands, so memory runs through the legacy symmemory program for now. Update SymDesk to use Brain's memory.",
                icon: .warning, label: "Needs Update"
            )
        case .processUnreadable:
            return card(
                "SymDesk could not open your Brain memory database, so memory runs through the legacy symmemory program. Check the permissions of the database file and its folder; \(statusCommand) shows the cause.",
                icon: .warning, label: "Copy Status Command", action: .copyCommand(statusCommand)
            )
        case .processUnchecked:
            return card(
                "SymDesk could not look at your Brain memory database, so memory runs through the legacy symmemory program. Check that its folder is readable; \(statusCommand) shows where it looks.",
                icon: .warning, label: "Copy Status Command", action: .copyCommand(statusCommand)
            )
        case .processUncheckedNotInspected:
            return card(
                "SymDesk could not inspect your Brain memory database without changing anything (it may be busy or large), so memory runs through the legacy symmemory program for now. A real memory command may still open it. Try again in a moment; \(statusCommand) shows the reason.",
                icon: .warning, label: "Copy Status Command", action: .copyCommand(statusCommand)
            )
        case .needsUpdate:
            return card(
                "Your Brain memory was written by a newer Brain than this SymDesk understands. Update SymDesk to use it; everything else keeps working.",
                icon: .warning, label: "Needs Update"
            )
        case .unreadable:
            return card(
                "SymDesk could not open your Brain memory database, so memory is off. Check the permissions of the database file and its folder; \(statusCommand) shows the cause. Everything else keeps working.",
                icon: .warning, label: "Copy Status Command", action: .copyCommand(statusCommand)
            )
        case .unchecked:
            return card(
                "SymDesk could not look at your Brain memory database, so memory is off. Check that its folder is readable; \(statusCommand) shows where it looks. Everything else keeps working.",
                icon: .warning, label: "Copy Status Command", action: .copyCommand(statusCommand)
            )
        case .uncheckedNotInspected:
            return card(
                "SymDesk could not inspect your Brain memory database without changing anything (it may be busy or large), so memory shows as off here. A real memory command may still open it. Try again in a moment; \(statusCommand) shows the reason. Everything else keeps working.",
                icon: .warning, label: "Copy Status Command", action: .copyCommand(statusCommand)
            )
        case .unavailable:
            return card(
                "No memory yet. Symaira Brain keeps it; once Brain has created one, SymDesk uses it automatically. Everything else works without it.",
                icon: .warning, label: "About Brain", action: .openDocs(brain)
            )
        case .processMissing:
            return card(
                "SYMDESK_MEMORY is set to process, but the symmemory program was not found on your PATH, so memory is off. Install symmemory or unset SYMDESK_MEMORY to use Brain's built-in memory.",
                icon: .warning, label: "Not Found"
            )
        case .notBuiltIn:
            return card(
                "This SymDesk build has no built-in Brain memory and no symmemory program was found, so memory is off. Install the standard SymDesk build to use Brain's memory.",
                icon: .warning, label: "Not Built In"
            )
        }
    }
}
