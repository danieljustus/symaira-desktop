import Darwin
import Foundation
import SymBrainCore

/// The `symbrain` path the user typed in Settings (`brain.binaryPathOverride`),
/// checked before it is used. An override is an absolute path to an existing,
/// executable regular file; `~` means the home folder. A path that is not
/// usable is reported as invalid and is never replaced by another binary:
/// someone who chose a path wants that file or an explicit error.
enum BrainBinaryOverride: Equatable {
    /// Nothing entered: find `symbrain` in the app, on PATH and in the install folders.
    case automatic
    /// The expanded, standardized path of an executable file.
    case valid(URL)
    /// Why the entry cannot be used, phrased as the next step.
    case invalid(String)

    static func validate(_ raw: String, home: String = NSHomeDirectory()) -> BrainBinaryOverride {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .automatic }
        let expanded = SymBrainClient.expandingTilde(trimmed, home: home)
        guard expanded.hasPrefix("/") else {
            return .invalid("Enter the full path, starting with / or ~/. A relative path or ~user is never used.")
        }
        let path = URL(fileURLWithPath: expanded).standardizedFileURL.path
        var info = stat()
        guard stat(path, &info) == 0 else {
            return .invalid("No file exists at \(path). Check the path or clear the field to auto-detect.")
        }
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            return .invalid("\(path) is a folder. Enter the path of the Symaira CLI file itself.")
        case S_IFREG:
            break
        default:
            return .invalid("\(path) is not a regular file. Enter the path of the Symaira CLI program.")
        }
        guard FileManager.default.isExecutableFile(atPath: path) else {
            return .invalid("\(path) is not executable. Run chmod +x on it or choose another file.")
        }
        return .valid(URL(fileURLWithPath: path))
    }

    var url: URL? {
        if case .valid(let url) = self { return url }
        return nil
    }

    var reason: String? {
        if case .invalid(let reason) = self { return reason }
        return nil
    }
}
