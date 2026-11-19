import SymMeetCore
import XCTest

@testable import SymDesk

/// The meeting folder is published in one rename: a reader sees nothing or the
/// complete meeting (review I4). The layout and the manifest bytes are the
/// ones `MeetingStore.create` produces, which the Rust readers and the Meet
/// agent rely on.
final class MeetingFinalizerTests: XCTestCase {
    private let trackNames = ["system-audio.caf", "microphone.caf"]
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        super.tearDown()
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "meeting-finalizer-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        return root
    }

    /// A fixed manifest, so two stores can be compared byte for byte.
    private func makeManifest(id: UUID = UUID()) -> MeetingManifest {
        let stamp = Date(timeIntervalSince1970: 1_800_000_000)
        return MeetingManifest(
            meetingID: id, source: .liveCapture, createdAt: stamp, updatedAt: stamp,
            audioTracks: [
                AudioTrack(
                    trackID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
                    kind: .system, relativePath: "system-audio.caf"),
                AudioTrack(
                    trackID: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
                    kind: .microphone, relativePath: "microphone.caf"),
            ],
            consent: ConsentState(status: .authorized, authorizedAt: stamp, expiresAt: stamp),
            retention: RetentionMetadata(policy: .keep))
    }

    private func makeStaging(root: URL, id: UUID) throws -> (URL, [MeetingFinalizer.Track]) {
        let staging = root.appending(
            path: "meetings/.recording-\(id.uuidString.lowercased())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        var tracks: [MeetingFinalizer.Track] = []
        for name in trackNames {
            let url = staging.appending(path: name)
            try Data("audio-\(name)".utf8).write(to: url)
            tracks.append(MeetingFinalizer.Track(source: url, fileName: name))
        }
        return (staging, tracks)
    }

    private func names(in directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    private func permissions(_ url: URL) throws -> Int? {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?
            .intValue
    }

    // MARK: Success

    func testPublishedLayoutAndManifestBytesEqualMeetingStoreCreate() async throws {
        let id = UUID()
        let manifest = makeManifest(id: id)
        let key = id.uuidString.lowercased()

        // Through the finalizer.
        let rootA = try makeRoot()
        try MeetingFinalizer.prepareMeetingsDirectory(dataRoot: rootA)
        let (stagingA, tracksA) = try makeStaging(root: rootA, id: id)
        try await MeetingFinalizer(dataRoot: rootA).finalize(manifest: manifest, tracks: tracksA)
        try? FileManager.default.removeItem(at: stagingA)

        // The reference: the store alone, with the tracks put next to it.
        let rootB = try makeRoot()
        try await MeetingStore(dataRoot: rootB).create(manifest)
        let directoryB = rootB.appending(path: "meetings/\(key)", directoryHint: .isDirectory)
        for name in trackNames {
            try Data("audio-\(name)".utf8).write(to: directoryB.appending(path: name))
        }
        let directoryA = rootA.appending(path: "meetings/\(key)", directoryHint: .isDirectory)

        XCTAssertEqual(try names(in: directoryA), try names(in: directoryB))
        for name in try names(in: directoryB) {
            XCTAssertEqual(
                try Data(contentsOf: directoryA.appending(path: name)),
                try Data(contentsOf: directoryB.appending(path: name)), "bytes of \(name)")
            XCTAssertEqual(
                try permissions(directoryA.appending(path: name)),
                try permissions(directoryB.appending(path: name)), "permissions of \(name)")
        }
        XCTAssertEqual(try permissions(directoryA), 0o700, "meeting folder")
        XCTAssertEqual(try permissions(directoryB), 0o700)
        XCTAssertEqual(try permissions(rootA.appending(path: "meetings")), 0o700, "meetings folder")
        XCTAssertEqual(try permissions(rootB.appending(path: "meetings")), 0o700)

        // Nothing else is left: no work area at the data root, no entry beside
        // the meeting in `meetings/` (the staging folder was removed above).
        XCTAssertEqual(try names(in: rootA), ["meetings"])
        XCTAssertEqual(try names(in: rootA.appending(path: "meetings")), [key])

        let list = try await MeetingStore(dataRoot: rootA).list()
        XCTAssertEqual(list.meetings.map(\.meetingID), [id])
        XCTAssertTrue(list.diagnostics.isEmpty)
    }

    // MARK: Failure at each step

    func testAFailureAtAnyStepLeavesNoMeetingFolderAndPutsTheTracksBack() async throws {
        let steps: [FinalizeStep] = [
            .checkTracks, .createWorkArea, .writeManifest,
            .moveTrack("system-audio.caf"), .moveTrack("microphone.caf"), .publish,
        ]
        struct Injected: Error {}
        for failing in steps {
            let root = try makeRoot()
            try MeetingFinalizer.prepareMeetingsDirectory(dataRoot: root)
            let id = UUID()
            let (staging, tracks) = try makeStaging(root: root, id: id)
            let finalizer = MeetingFinalizer(
                dataRoot: root,
                beforeStep: { step in if step == failing { throw Injected() } })

            do {
                try await finalizer.finalize(manifest: makeManifest(id: id), tracks: tracks)
                XCTFail("\(failing) did not fail")
                continue
            } catch let error as MeetingFinalizeError {
                XCTAssertEqual(error.step, failing)
                XCTAssertTrue(
                    error.localizedDescription.contains(failing.activity), error.localizedDescription)
            }

            let key = id.uuidString.lowercased()
            XCTAssertFalse(
                FileManager.default.fileExists(
                    atPath: root.appending(path: "meetings/\(key)").path), "final folder after \(failing)")
            XCTAssertEqual(
                try names(in: root.appending(path: "meetings")), [".recording-\(key)"],
                "only the staging folder remains after \(failing)")
            XCTAssertEqual(try names(in: root), ["meetings"], "work area removed after \(failing)")
            XCTAssertEqual(try names(in: staging), trackNames.sorted(), "tracks back after \(failing)")
            for name in trackNames {
                XCTAssertEqual(
                    try String(contentsOf: staging.appending(path: name), encoding: .utf8),
                    "audio-\(name)")
            }
            let list = try await MeetingStore(dataRoot: root).list()
            XCTAssertTrue(list.meetings.isEmpty, "\(failing)")
            XCTAssertTrue(list.diagnostics.isEmpty, "\(failing)")
        }
    }

    func testAFailedMoveBackKeepsTheWorkAreaWithTheAudio() async throws {
        struct Injected: Error {}
        struct MoveBackFailed: Error {}
        let root = try makeRoot()
        try MeetingFinalizer.prepareMeetingsDirectory(dataRoot: root)
        let id = UUID()
        let key = id.uuidString.lowercased()
        let (staging, tracks) = try makeStaging(root: root, id: id)
        let workArea = root.appending(path: ".finalize-\(key)", directoryHint: .isDirectory)
        let finalizer = MeetingFinalizer(
            dataRoot: root,
            beforeStep: { step in if step == .publish { throw Injected() } },
            moveTrack: { from, to in
                // Moving microphone.caf back into staging fails; every other move works.
                if to.lastPathComponent == "microphone.caf", to.path.contains("/.recording-") {
                    throw MoveBackFailed()
                }
                try FileManager.default.moveItem(at: from, to: to)
            })

        do {
            try await finalizer.finalize(manifest: makeManifest(id: id), tracks: tracks)
            XCTFail("publish must fail")
        } catch let error as MeetingFinalizeError {
            XCTAssertEqual(error.step, .publish)
            XCTAssertEqual(error.retainedWorkArea?.standardizedFileURL, workArea.standardizedFileURL)
            XCTAssertTrue(
                error.localizedDescription.contains(workArea.path), error.localizedDescription)
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "meetings/\(key)").path))
        XCTAssertEqual(try names(in: staging), ["system-audio.caf"], "the other track is back")
        let kept = workArea.appending(path: "meetings/\(key)/microphone.caf")
        XCTAssertEqual(try String(contentsOf: kept, encoding: .utf8), "audio-microphone.caf")
        XCTAssertEqual(
            StagingRecovery.leftovers(dataRoot: root, excludingMeetingID: nil).map(\.lastPathComponent),
            [".finalize-\(key)", ".recording-\(key)"], "both show up as leftovers")
    }

    func testAMissingTrackFileFailsBeforeAnythingIsWritten() async throws {
        let root = try makeRoot()
        let id = UUID()
        let (staging, tracks) = try makeStaging(root: root, id: id)
        try FileManager.default.removeItem(at: staging.appending(path: "microphone.caf"))
        do {
            try await MeetingFinalizer(dataRoot: root).finalize(
                manifest: makeManifest(id: id), tracks: tracks)
            XCTFail("a missing track must fail")
        } catch let error as MeetingFinalizeError {
            XCTAssertEqual(error.step, .checkTracks)
        }
        XCTAssertEqual(try names(in: root), ["meetings"])
        XCTAssertEqual(try names(in: staging), ["system-audio.caf"])
    }

    func testAnExistingMeetingFolderIsNeverReplaced() async throws {
        let root = try makeRoot()
        let id = UUID()
        let key = id.uuidString.lowercased()
        let existing = root.appending(path: "meetings/\(key)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: existing.appending(path: "marker"))
        let (staging, tracks) = try makeStaging(root: root, id: id)

        do {
            try await MeetingFinalizer(dataRoot: root).finalize(
                manifest: makeManifest(id: id), tracks: tracks)
            XCTFail("must refuse an existing meeting folder")
        } catch let error as MeetingFinalizeError {
            XCTAssertEqual(error.step, .publish)
        }
        XCTAssertEqual(try names(in: existing), ["marker"])
        XCTAssertEqual(try names(in: staging), trackNames.sorted())
        XCTAssertEqual(try names(in: root), ["meetings"])
    }

    // MARK: Leftovers

    func testLeftoversIgnoreVisibleFoldersAndFilesAndTheRunningCapture() throws {
        let root = try makeRoot()
        let meetings = root.appending(path: "meetings", directoryHint: .isDirectory)
        let running = UUID().uuidString.lowercased()
        let other = UUID().uuidString.lowercased()
        for name in [".recording-\(running)", ".recording-\(other)", UUID().uuidString.lowercased()] {
            try FileManager.default.createDirectory(
                at: meetings.appending(path: name), withIntermediateDirectories: true)
        }
        try Data().write(to: meetings.appending(path: ".recording-not-a-folder"))
        let found = StagingRecovery.leftovers(dataRoot: root, excludingMeetingID: running)
        XCTAssertEqual(found.map(\.lastPathComponent), [".recording-\(other)"])
    }
}
