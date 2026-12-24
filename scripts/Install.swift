import CoreServices
import Foundation

// Install only a verified viewer, without merging resources into the previous
// bundle or interrupting a running session. The next launch uses the new copy.
let source = URL(fileURLWithPath: CommandLine.arguments[1])
let requirement = CommandLine.arguments[2]
let applications = URL(fileURLWithPath: "/Applications", isDirectory: true)
let destination = applications.appendingPathComponent("TailRemote Client.app")
let files = FileManager.default

func verify(_ bundle: URL) throws {
    let check = Process()
    check.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
    check.arguments = ["--verify", "--deep", "--strict", "-R=" + requirement, bundle.path]
    try check.run()
    check.waitUntilExit()
    guard check.terminationStatus == 0 else {
        throw NSError(domain: "Install", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "The app at \(bundle.path) does not match the signed viewer."
        ])
    }
}

func install() throws {
    let staging = applications.appendingPathComponent(".TailRemoteClient-\(UUID().uuidString)")
    try files.createDirectory(at: staging, withIntermediateDirectories: false,
                              attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: staging) }
    let copy = staging.appendingPathComponent(destination.lastPathComponent)
    try files.copyItem(at: source, to: copy)
    try verify(copy)
    let exists = files.fileExists(atPath: destination.path)
    if exists {
        guard try destination.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
            throw CocoaError(.fileWriteFileExists)
        }
        try verify(destination)
    }
    // Both paths are on the same volume. A failed swap leaves the old app intact.
    let mode = exists ? RENAME_SWAP : RENAME_EXCL
    guard renamex_np(copy.path, destination.path, UInt32(mode)) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    let status = LSRegisterURL(destination as CFURL, true)
    if status != noErr { fputs("Launch Services registration returned \(status).\n", stderr) }
    print("Installed \(destination.path)")
}

do {
    try install()
} catch {
    fputs("Could not install \(destination.path). \(error.localizedDescription)\n", stderr)
    exit(1)
}
