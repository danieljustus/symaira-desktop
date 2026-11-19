import Foundation
import SymMeetCore

// Moves a finished capture into the Meet store so a reader never sees a meeting
// whose manifest points at missing tracks (review I4), and finds what a crash
// left behind (review M4).
//
// `MeetingStore.create` refuses an existing directory and writes the manifest
// itself, so it cannot be pointed at the capture's staging folder. Instead the
// meeting is assembled next to the store, in a hidden work area with a store of
// its own (`<dataRoot>/.finalize-<id>/meetings/<id>`): the store writes the
// manifest and the log files with its own encoder and permissions, the tracks
// move in, and one rename publishes the finished folder as
// `<dataRoot>/meetings/<id>`. The listing of `meetings/` therefore shows
// either nothing or the complete meeting.

/// The steps of `MeetingFinalizer.finalize`, named so a test can fail each one.
enum FinalizeStep: Hashable, Sendable {
    case checkTracks
    case createWorkArea
    case writeManifest
    case moveTrack(String)
    case publish

    /// For the failure message: what was being done.
    var activity: String {
        switch self {
        case .checkTracks: "checking the recorded audio"
        case .createWorkArea: "preparing the meeting folder"
        case .writeManifest: "writing the meeting manifest"
        case .moveTrack(let name): "moving \(name)"
        case .publish: "publishing the meeting folder"
        }
    }
}

struct MeetingFinalizeError: LocalizedError {
    let step: FinalizeStep
    let underlying: any Error
    /// Set when a track could not be moved back: the work area is then kept,
    /// because it still holds that audio.
    var retainedWorkArea: URL? = nil

    var errorDescription: String? {
        let base =
            "Saving the recording failed while \(step.activity): "
            + MeetingRecorder.describe(underlying)
        guard let retainedWorkArea else { return base }
        return base
            + " Some recorded audio could not be moved back and is kept in \(retainedWorkArea.path)."
    }
}

struct MeetingFinalizer: Sendable {
    struct Track: Sendable, Equatable {
        let source: URL
        let fileName: String
    }

    typealias Hook = @Sendable (FinalizeStep) throws -> Void
    typealias Mover = @Sendable (_ from: URL, _ to: URL) throws -> Void

    let dataRoot: URL
    /// Called before each step; a throw fails that step. Tests only.
    var beforeStep: Hook = { _ in }
    /// Moves one track file. Tests replace it to fail a move-back.
    var moveTrack: Mover = { try FileManager.default.moveItem(at: $0, to: $1) }

    /// Prefix of the work areas this type creates next to `meetings/`.
    static let workAreaPrefix = ".finalize-"

    /// Creates `<dataRoot>/meetings` with `0700` the way the store does, so the
    /// capture's staging folder is not created under default permissions.
    static func prepareMeetingsDirectory(dataRoot: URL) throws {
        let layout = ArtifactLayout(dataRoot: dataRoot)
        try FileManager.default.createDirectory(
            at: layout.meetingsDirectory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: layout.meetingsDirectory.path)
    }

    /// Stores `manifest` and `tracks` as one meeting. On any failure the meeting
    /// folder does not exist, the tracks are back where they came from, and the
    /// work area is gone; the thrown error names the step. If a track cannot be
    /// moved back, the work area is kept instead of deleted, because it still
    /// holds that audio, and the error names it (`retainedWorkArea`).
    func finalize(manifest: MeetingManifest, tracks: [Track]) async throws {
        let fileManager = FileManager.default
        let layout = ArtifactLayout(dataRoot: dataRoot)
        let id = manifest.meetingID.uuidString.lowercased()
        let workRoot = layout.dataRoot.appending(
            path: Self.workAreaPrefix + id, directoryHint: .isDirectory)
        let workLayout = ArtifactLayout(dataRoot: workRoot)
        let workMeeting = workLayout.meetingDirectory(id)
        var moved: [(from: URL, to: URL)] = []
        var step = FinalizeStep.checkTracks

        do {
            try beforeStep(step)
            for track in tracks where !fileManager.fileExists(atPath: track.source.path) {
                throw CocoaError(
                    .fileNoSuchFile,
                    userInfo: [NSFilePathErrorKey: track.source.path])
            }

            step = .createWorkArea
            try beforeStep(step)
            try fileManager.createDirectory(
                at: workRoot, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])

            step = .writeManifest
            try beforeStep(step)
            try await MeetingStore(dataRoot: workRoot).create(manifest)

            for track in tracks {
                step = .moveTrack(track.fileName)
                try beforeStep(step)
                let destination = workMeeting.appending(
                    path: track.fileName, directoryHint: .notDirectory)
                try moveTrack(track.source, destination)
                moved.append((from: track.source, to: destination))
            }

            step = .publish
            try beforeStep(step)
            try Self.prepareMeetingsDirectory(dataRoot: dataRoot)
            let final = layout.meetingDirectory(id)
            guard !fileManager.fileExists(atPath: final.path) else { throw StoreError.alreadyExists }
            try fileManager.moveItem(at: workMeeting, to: final)
        } catch {
            var restored = true
            for entry in moved.reversed() {
                do {
                    try moveTrack(entry.to, entry.from)
                } catch {
                    restored = false
                }
            }
            // Deleting the work area after a failed move-back would delete audio.
            if restored { try? fileManager.removeItem(at: workRoot) }
            throw MeetingFinalizeError(
                step: step, underlying: error, retainedWorkArea: restored ? nil : workRoot)
        }
        try? fileManager.removeItem(at: workRoot)
    }
}

/// What an interrupted session leaves behind: capture staging folders and
/// half-assembled work areas. Both are hidden, so neither the store's listing
/// nor `symdesk meeting available` shows them. Nothing here deletes or imports.
enum StagingRecovery {
    static let stagingPrefix = ".recording-"

    /// Hidden folders from this or an earlier session, excluding the capture
    /// that is running now (`excludingMeetingID`).
    static func leftovers(dataRoot: URL, excludingMeetingID: String?) -> [URL] {
        let layout = ArtifactLayout(dataRoot: dataRoot)
        let fileManager = FileManager.default
        var found: [URL] = []
        for (directory, prefix) in [
            (layout.meetingsDirectory, stagingPrefix),
            (layout.dataRoot, MeetingFinalizer.workAreaPrefix),
        ] {
            let entries =
                (try? fileManager.contentsOfDirectory(
                    at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: []))
                ?? []
            for entry in entries {
                let name = entry.lastPathComponent
                guard name.hasPrefix(prefix) else { continue }
                var isDirectory: ObjCBool = false
                guard fileManager.fileExists(atPath: entry.path, isDirectory: &isDirectory),
                    isDirectory.boolValue
                else { continue }
                if let excludingMeetingID, name.dropFirst(prefix.count) == excludingMeetingID {
                    continue
                }
                found.append(entry)
            }
        }
        return found.sorted { $0.path < $1.path }
    }
}
