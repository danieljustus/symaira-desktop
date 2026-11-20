import SymMeetCore
import XCTest

@testable import SymDesk

/// The model side of in-process transcription against a real `ModelStore` in a temporary folder
/// (a few bytes of payload; no model, no network, no engine).
final class RecordingTranscriptionBackendTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "backend-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func installTinyModel(into store: ModelStore) async throws -> URL {
        let staging = try await store.prepareDownload(for: "tiny")
        let payload = staging.appending(path: "payload", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: payload.appending(path: "weights.bin"))
        _ = try await store.publish("tiny", from: staging)
        return root.appending(path: "tiny", directoryHint: .isDirectory)
    }

    /// Re-review N-4: Try Again on a damaged model must be able to download it again. The
    /// installer keeps an existing folder and verifies it, so a damaged one is removed first;
    /// an intact or missing model is left alone.
    func testOnlyADamagedModelIsDiscarded() async throws {
        let store = ModelStore(root: root, catalog: .beta)
        let backend = LocalWhisperKitBackend(modelID: "tiny", store: store)
        let directory = try await installTinyModel(into: store)

        let intact = await backend.verifyModel()
        XCTAssertEqual(intact?.status, .installed)
        try await backend.discardDamagedModel()
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path), "an intact model stays")

        try Data("tampered".utf8).write(
            to: directory.appending(path: "payload/weights.bin"))
        let damaged = await backend.verifyModel()
        XCTAssertNil(damaged)
        let present = await backend.isModelPresent()
        XCTAssertTrue(present, "present, so the screen offers the automatic start")
        try await backend.discardDamagedModel()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path), "a damaged model goes")
        let presentAfter = await backend.isModelPresent()
        XCTAssertFalse(presentAfter)

        try await backend.discardDamagedModel()  // nothing there: no error
    }

    /// Every spelling of a verified-initializer call: `WhisperKitEngine(`, `WhisperKitEngine.init(`,
    /// `Self(` and a bare or `.init(` call, with any whitespace or line break. A declaration has
    /// `verified record:` and so does not match.
    static let verifiedCallPattern =
        #"\b(?:WhisperKitEngine|Self)\s*(?:\.\s*init\s*)?\(\s*verified\s*:|\binit\s*\(\s*verified\s*:"#

    /// Re-review MIN-2: every spelling of the verified call is matched, including `Self(` and a bare
    /// `.init(`, with whitespace and line breaks between the tokens.
    func testTheScanPatternCatchesEverySpellingOfTheVerifiedCall() throws {
        let pattern = try NSRegularExpression(pattern: Self.verifiedCallPattern)
        let spellings = [
            "WhisperKitEngine(verified: record, modelStore: store)",
            "try await WhisperKitEngine(\n    verified: record, modelStore: store)",
            "WhisperKitEngine.init(verified: record)",
            "WhisperKitEngine . init ( verified : record )",
            "Self(verified: record, modelStore: store)",
            "let engine = try await .init(verified: record, modelStore: store)",
            "init(verified: record, modelStore: store)",
            // Re-review M-A: the labelled initializer passed as a function value.
            "items.map(WhisperKitEngine.init(verified:))",
        ]
        for text in spellings {
            let hits = pattern.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
            XCTAssertEqual(hits, 1, "not caught: \(text)")
        }
    }

    /// Re-review M-A, N-1: a value reference to the initializer (`WhisperKitEngine.init`,
    /// `WhisperKitEngine.self.init` or `Self.init` without a call, or an implicit `.init` after
    /// `=`, `(`, `,`, `:`, `?` or `return`) can build the engine too, once a caller holds it as a
    /// function. The reference pattern matches those, and never a call (a call with a verified
    /// label is the call pattern's).
    static let verifiedReferencePattern =
        #"\b(?:WhisperKitEngine|Self)\s*(?:\.\s*self\s*)?\.\s*init\b(?!\s*\()"#
        + #"|(?:[=(,:?]|\breturn)\s*\.\s*init\b(?!\s*\()"#

    func testTheScanCatchesAValueReferenceToTheInitializer() throws {
        let pattern = try NSRegularExpression(pattern: Self.verifiedReferencePattern)
        let references = [
            "let make = WhisperKitEngine.init",
            "let make = Self.init",
            "items.map(WhisperKitEngine.init)",
            "let make = WhisperKitEngine . init\n",
            // Re-review N-1: no type name (the type comes from the annotation), and `.self.init`.
            "let make: (VerifiedModelRecord, ModelStore) async throws -> WhisperKitEngine = .init",
            "let make: (VerifiedModelRecord, ModelStore) async throws -> WhisperKitEngine =\n    .init\n",
            "items.map(.init)",
            "apply(WhisperKitEngine.self, make: .init, other: 1)",
            "return .init",
            "flag ? .init : other",
            "let make = WhisperKitEngine.self.init",
            "let make = WhisperKitEngine . self . init\n",
        ]
        for text in references {
            let hits = pattern.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
            XCTAssertEqual(hits, 1, "value reference not caught: \(text)")
        }
        let notReferences = [
            "WhisperKitEngine.init(modelID: \"tiny\")",
            "let engine = try await WhisperKitEngine.init(verified: record, modelStore: store)",
            "let engine = try await .init(verified: record, modelStore: store)",
            "let state: State = .init(count: 1)",
            "let engine = try await WhisperKitEngine.self.init(verified: record)",
            "// the .init is documented here",
            "let make = parser.initialize",
        ]
        for text in notReferences {
            let hits = pattern.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
            XCTAssertEqual(hits, 0, "a call is not a value reference: \(text)")
        }
    }

    /// Re-review N-3: the engine that skips the payload hash is built only from the record a
    /// verification returned. Only the backend may call the initializer, so a caller cannot pass
    /// an id nobody verified. The scan covers every Swift source of the app and of the meet package.
    func testOnlyTheBackendBuildsTheEngineFromAVerifiedRecord() throws {
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        // Every spelling of the call: the type name, the initializer name, any whitespace or line
        // break between the tokens. Counted per match, so a second call in the same file counts too.
        let pattern = try NSRegularExpression(pattern: Self.verifiedCallPattern)
        // Re-review M-A: a value reference (no call) counts too, so a caller cannot hold the
        // initializer as a function and apply it later.
        let referencePattern = try NSRegularExpression(pattern: Self.verifiedReferencePattern)
        var scanned = 0
        var calls: [String] = []
        var references: [String] = []
        for folder in ["Sources", "meet/Sources"] {
            let base = repo.appending(path: folder, directoryHint: .isDirectory)
            let walker = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil)
            while let url = walker?.nextObject() as? URL {
                guard url.pathExtension == "swift" else { continue }
                scanned += 1
                let text = try String(contentsOf: url, encoding: .utf8)
                let range = NSRange(text.startIndex..., in: text)
                for _ in 0..<pattern.numberOfMatches(in: text, range: range) {
                    calls.append(url.lastPathComponent)
                }
                for _ in 0..<referencePattern.numberOfMatches(in: text, range: range) {
                    references.append(url.lastPathComponent)
                }
            }
        }
        XCTAssertGreaterThan(scanned, 100, "the scan must see the sources, not an empty folder")
        XCTAssertEqual(
            calls, ["RecordingTranscriptionBackend.swift"],
            "exactly one call site of the verified initializer: the backend's")
        XCTAssertEqual(references, [], "no value reference to an initializer in any source")
    }
}
