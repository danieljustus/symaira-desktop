import Foundation

/// Base directory for test scratch space (callers append a unique component).
///
/// Defaults to the system temporary directory. Only when
/// `SYMAIRA_EXTERNAL_RUNTIME_ROOT` is set explicitly (and `CI` is not) is the
/// root validated to live on the external volume, so a developer who opts in
/// keeps test artifacts off the internal disk.
func symBrainTestTemporaryDirectory() -> URL {
#if os(macOS)
    let environment = ProcessInfo.processInfo.environment
    if environment["CI"]?.isEmpty != false,
       let rawRoot = environment["SYMAIRA_EXTERNAL_RUNTIME_ROOT"], !rawRoot.isEmpty {
        let fileManager = FileManager.default
        let nvmeRoot = URL(fileURLWithPath: "/Volumes/1TB_NVMe_SN850X", isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let runtimeRoot = URL(fileURLWithPath: rawRoot, isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        var nvmeIsDirectory = ObjCBool(false)
        var runtimeIsDirectory = ObjCBool(false)
        guard fileManager.fileExists(atPath: nvmeRoot.path, isDirectory: &nvmeIsDirectory),
              nvmeIsDirectory.boolValue,
              fileManager.fileExists(atPath: runtimeRoot.path, isDirectory: &runtimeIsDirectory),
              runtimeIsDirectory.boolValue,
              runtimeRoot.path == nvmeRoot.path || runtimeRoot.path.hasPrefix(nvmeRoot.path + "/") else {
            fatalError("SYMAIRA_EXTERNAL_RUNTIME_ROOT must be under /Volumes/1TB_NVMe_SN850X")
        }
        return runtimeRoot
    }
#endif
    return FileManager.default.temporaryDirectory
}
