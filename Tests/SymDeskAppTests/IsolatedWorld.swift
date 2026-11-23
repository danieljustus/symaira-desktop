import Foundation
import SymBrainCore

@testable import SymDesk

/// Everything a test that spawns a `symbrain` stub or writes preferences needs,
/// inside one throw-away folder (A2.4-fix I4).
///
/// - The child's `HOME` and `CFFIXED_USER_HOME` (and the XDG folders) point
///   into `root`, so even a real binary could only reach `root`.
/// - The client has no bundle, no PATH and no Homebrew prefixes: the only
///   binary it can run is the stub it is given, and that stub must live under
///   `root`. A real `symbrain` can therefore not be reached by accident.
/// - Preferences go to a defaults domain named by an absolute path below
///   `root`, so the plist is written there and not by cfprefsd into the real
///   `~/Library/Preferences`; `DefaultsIsolationTests` observes that path.
final class IsolatedWorld {
    let root: URL
    let home: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "isolated-world-\(UUID().uuidString)", directoryHint: .isDirectory)
            .standardizedFileURL
        home = root.appending(path: "home", directoryHint: .isDirectory)
        for folder in [home, home.appending(path: ".config"), home.appending(path: ".local/share"),
                       home.appending(path: ".cache")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
    }

    /// An empty folder under `root`.
    func folder(_ name: String) throws -> URL {
        let url = root.appending(path: "\(name)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The child environment: the real one is never inherited for these keys.
    var environment: [String: String] {
        [
            "HOME": home.path,
            "CFFIXED_USER_HOME": home.path,
            "XDG_CONFIG_HOME": home.appending(path: ".config").path,
            "XDG_DATA_HOME": home.appending(path: ".local/share").path,
            "XDG_CACHE_HOME": home.appending(path: ".cache").path,
        ]
    }

    /// A client that runs only `stub` (or nothing), with the isolated environment.
    func client(stub: URL?) -> SymBrainClient {
        if let stub {
            precondition(
                stub.standardizedFileURL.path.hasPrefix(root.path + "/"),
                "a test may only run a stub inside its isolated folder, never \(stub.path)")
        }
        return SymBrainClient(
            userOverride: stub, searchPATH: "", extraDirectories: [], bundle: nil, environment: environment)
    }

    /// The defaults domain path (without `.plist`) and the file it produces.
    var defaultsDomain: String { root.appending(path: "prefs").path }
    var defaultsPlist: URL { root.appending(path: "prefs.plist") }

    func defaults() -> UserDefaults {
        UserDefaults(suiteName: defaultsDomain)!
    }
}
