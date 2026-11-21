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
                        .lineLimit(3)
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
    /// retired `symmemory` repository or tap.
    static func memoryCard(for status: MemoryStatus?) -> DiscoverCard {
        let brain = URL(string: "https://github.com/danieljustus/symaira-brain") ?? URL(string: "https://apple.com")!
        let title = "Memory (RAG/Graph)"
        guard let status else {
            return DiscoverCard(
                id: "memory",
                group: .automateAgents,
                title: title,
                description: "The memory state could not be read from this symdesk. Update SymDesk to see it.",
                icon: .help,
                actionLabel: "Unknown",
                action: .noop
            )
        }
        switch status.kind {
        case .embedded:
            return DiscoverCard(
                id: "memory",
                group: .automateAgents,
                title: title,
                description: "Brain's memory is built into SymDesk and your Brain memory database is in use — nothing to install.",
                icon: .verified,
                actionLabel: "Built in",
                action: .noop
            )
        case .process:
            return DiscoverCard(
                id: "memory",
                group: .automateAgents,
                title: title,
                description: "Memory is served by the legacy symmemory program on your PATH. Brain's built-in memory takes over once Brain has created a memory.",
                icon: .verified,
                actionLabel: "Active",
                action: .noop
            )
        case .needsUpdate:
            return DiscoverCard(
                id: "memory",
                group: .automateAgents,
                title: title,
                description: "Your Brain memory was written by a newer Brain than this SymDesk understands. Update SymDesk to use it; everything else keeps working.",
                icon: .warning,
                actionLabel: "Needs update",
                action: .noop
            )
        case .unavailable:
            return DiscoverCard(
                id: "memory",
                group: .automateAgents,
                title: title,
                description: "No memory yet. Symaira Brain keeps it; once Brain has created one, SymDesk uses it automatically. Everything else works without it.",
                icon: .warning,
                actionLabel: "About Brain",
                action: .openDocs(brain)
            )
        }
    }
}
