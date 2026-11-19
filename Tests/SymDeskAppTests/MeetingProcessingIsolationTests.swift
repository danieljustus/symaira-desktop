import XCTest

/// Structural guard for the transcription job, in the pattern of `RecordingIsolationTests` and
/// `DictationIsolationTests`: the job starts only from the Meetings screen's row, the menu bar
/// status row or the recorder's stored hook; no MCP tool, CLI command, URL, intent, script or
/// notification reaches it; the processing code never opens the microphone; and what can use the
/// network is confined to the model backend, called from the one job function.
///
/// Tokens are whole identifiers in code with comments removed. The detector has a mutation test.
final class MeetingProcessingIsolationTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static let appSources = root.appending(path: "Sources/SymDeskApp", directoryHint: .isDirectory)
    private static let coreSources = root.appending(path: "Sources/SymDeskCore", directoryHint: .isDirectory)
    private static let crates = root.appending(path: "crates", directoryHint: .isDirectory)
    private static let meetFolder = appSources.appending(path: "Meet", directoryHint: .isDirectory)

    /// The processor's entry points: everything that starts, stops or reaches the job.
    static let entryPoints = [
        "beginTranscription", "cancelProcessing", "handleStoredRecording", "shutdownForQuit",
    ]

    /// Where each entry point may be named, with the exact number of whole-identifier uses
    /// (declaration included).
    static let allowedUses: [String: [String: Int]] = [
        // Declarations.
        "Sources/SymDeskApp/Meet/MeetingProcessor.swift": [
            "beginTranscription": 1, "cancelProcessing": 1, "handleStoredRecording": 1,
            "shutdownForQuit": 1,
        ],
        // The row buttons (Transcribe, Try Again) and the Cancel buttons of the row and of the
        // menu bar status row.
        "Sources/SymDeskApp/Meet/ProcessingViews.swift": [
            "beginTranscription": 1, "cancelProcessing": 2,
        ],
        // The recorder's stored hook, and the two quit confirmations (job only, and recording).
        "Sources/SymDeskApp/Meet/AppLifecycle.swift": [
            "handleStoredRecording": 1, "shutdownForQuit": 2,
        ],
    ]

    /// Capture, permission and screen APIs: processing must never reach them.
    static let microphoneTokens = [
        "AVAudioEngine", "AVCaptureDevice", "AVCaptureSession", "AVAudioSession", "AVAudioRecorder",
        "CaptureSession", "CaptureSessionConfiguration", "CapturePermissionService",
        "MicrophoneAudioSource", "ScreenAudioSource", "SCStream", "SCShareableContent",
        "CGRequestScreenCaptureAccess", "SymMeetCapture", "requestAccess",
    ]

    /// Network-capable pieces: confined to the live backend.
    static let networkTokens = ["URLSession", "WhisperKitModelInstaller", "URLRequest"]

    static func occurrences(of token: String, in text: String) -> Int {
        DictationIsolationTests.occurrences(of: token, in: text)
    }

    private func files(under directory: URL, extensions: Set<String>) throws -> [URL] {
        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey]),
            "cannot read \(directory.path)")
        var result: [URL] = []
        for case let url as URL in enumerator where extensions.contains(url.pathExtension) {
            result.append(url)
        }
        XCTAssertFalse(result.isEmpty, "no files under \(directory.path): wrong layout?")
        return result.sorted { $0.path < $1.path }
    }

    private func relative(_ url: URL) -> String {
        String(url.path.dropFirst(Self.root.path.count + 1))
    }

    private func text(_ url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }

    func testTheEntryPointsAreNamedOnlyWhereTheyAreMeant() throws {
        var violations: [String] = []
        var seen: [String: [String: Int]] = [:]
        let everything =
            try files(under: Self.appSources, extensions: ["swift", "plist", "entitlements"])
            + files(under: Self.coreSources, extensions: ["swift"])
            + files(under: Self.crates, extensions: ["rs", "json"])
        for url in everything {
            let source = try text(url)
            for token in Self.entryPoints {
                let count = Self.occurrences(of: token, in: source)
                guard count > 0 else { continue }
                seen[relative(url), default: [:]][token] = count
            }
        }
        for (file, counts) in seen where counts != Self.allowedUses[file] {
            violations.append("\(file): \(counts) (allowed: \(Self.allowedUses[file] ?? [:]))")
        }
        for (file, allowed) in Self.allowedUses where seen[file] != allowed {
            violations.append("\(file): expected \(allowed), found \(seen[file] ?? [:])")
        }
        XCTAssertEqual(violations.sorted(), [], "the processing entry points moved")
    }

    func testNoCrateAndNoCoreSourceNamesTheJobOrItsLibraryEntryPoint() throws {
        let names = ["MeetingProcessor", "transcribeRecording", "TranscriptionPipeline", "PostRecordingPipeline"]
        for url in try files(under: Self.crates, extensions: ["rs", "json"])
        + files(under: Self.coreSources, extensions: ["swift"]) {
            let source = try text(url)
            for name in names {
                XCTAssertEqual(
                    Self.occurrences(of: name, in: source), 0,
                    "\(relative(url)) must not name \(name): no MCP tool or CLI command starts a job")
            }
        }
    }

    func testTheLibraryEntryPointsAreUsedOnlyByTheProcessor() throws {
        for url in try files(under: Self.appSources, extensions: ["swift"]) {
            let source = try text(url)
            for name in ["transcribeRecording", "TranscriptionPipeline", "PostRecordingPipeline", "JobRecovery"] {
                let count = Self.occurrences(of: name, in: source)
                if relative(url) == "Sources/SymDeskApp/Meet/MeetingProcessor.swift" { continue }
                XCTAssertEqual(count, 0, "\(relative(url)) names \(name) outside MeetingProcessor.swift")
            }
        }
    }

    func testProcessingNeverTouchesTheMicrophoneOrTheScreen() throws {
        for name in ["MeetingProcessor.swift", "RecordingTranscriptionBackend.swift", "ProcessingViews.swift"] {
            let source = try text(Self.meetFolder.appending(path: name))
            XCTAssertEqual(
                Self.hits(of: Self.microphoneTokens, in: source), [],
                "\(name) must not reach capture, microphone or screen APIs")
        }
    }

    func testTheNetworkIsReachedOnlyThroughTheBackendAndOnlyForAnInstall() throws {
        for url in try files(under: Self.appSources, extensions: ["swift"]) {
            let source = try text(url)
            let isBackend = relative(url) == "Sources/SymDeskApp/Meet/RecordingTranscriptionBackend.swift"
            let hits = Self.hits(of: Self.networkTokens, in: source)
            if isBackend { continue }
            // Other app code has its own network use (for example the Ask panel); the Meet
            // processing files and the Meet folder must have none.
            if url.path.hasPrefix(Self.meetFolder.path) {
                XCTAssertEqual(hits, [], "\(relative(url)) reaches the network")
            }
        }
        // `installModel` is called in one place, and nothing calls it before the user acted:
        // the processor reaches it only from the job function, which starts from the three entry
        // points, with an automatic start only when the model is already installed.
        let processor = try text(Self.meetFolder.appending(path: "MeetingProcessor.swift"))
        XCTAssertEqual(Self.occurrences(of: "installModel", in: processor), 1)
    }

    /// The automatic start never installs: it is gated on `userInitiated`.
    func testTheAutomaticStartPassesNoConsentToDownload() throws {
        let processor = Self.stripped(try text(Self.meetFolder.appending(path: "MeetingProcessor.swift")))
        let start = try XCTUnwrap(processor.range(of: "func handleStoredRecording("))
        let end = try XCTUnwrap(
            processor.range(of: "func beginTranscription(", range: start.upperBound..<processor.endIndex))
        let body = String(processor[start.lowerBound..<end.lowerBound])
        XCTAssertTrue(body.contains("userInitiated: false"), body)
        XCTAssertFalse(body.contains("userInitiated: true"), body)
        let user = try XCTUnwrap(
            processor.range(of: "func beginTranscription(", range: start.upperBound..<processor.endIndex))
        let userBody = String(processor[user.lowerBound...].prefix(600))
        XCTAssertTrue(userBody.contains("userInitiated: true"), userBody)
    }

    static func stripped(_ text: String) -> String {
        RecordingIsolationTests.stripComments(text)
    }

    static func hits(of tokens: [String], in text: String) -> [String] {
        DictationIsolationTests.hits(of: tokens, in: text)
    }

    /// Mutation check of the detector: each token is seen, prose in a comment is not.
    func testTheDetectorSeesEachTokenAndIgnoresComments() {
        for token in Self.entryPoints + Self.microphoneTokens + Self.networkTokens {
            XCTAssertEqual(Self.occurrences(of: token, in: "let a = \(token)(1)"), 1, token)
            XCTAssertEqual(Self.occurrences(of: token, in: "// \(token) is forbidden here"), 0, token)
            XCTAssertEqual(Self.occurrences(of: token, in: "let not\(token)X = 1"), 0, token)
        }
    }
}
