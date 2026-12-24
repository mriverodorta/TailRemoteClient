import Foundation
import Security
import CoreServices

// Updates stay private. Use the running viewer's designated requirement, never a
// certificate or an installer supplied by the update itself.
enum ViewerUpdate {
    static let installed = URL(fileURLWithPath: "/Applications/TailRemote Client.app", isDirectory: true)

    static func verify(_ url: URL, using requirement: SecRequirement) throws -> Int {
        var code: SecStaticCode?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures)
        guard try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
              let code, SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else {
            throw ViewerError("This copy is damaged or signed by a different identity.")
        }
        let data = try Data(contentsOf: url.appendingPathComponent("Contents/Info.plist"))
        let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        guard info?["CFBundleIdentifier"] as? String == "local.tailremoteclient.viewer",
              info?["CFBundleExecutable"] as? String == "TailRemoteClient" else {
            throw ViewerError("Choose a signed TailRemote Client app.")
        }
        return info?["ViewerBuildTime"] as? Int ?? 0
    }

    static func install(_ candidate: URL) throws {
        guard Bundle.main.bundleURL.standardizedFileURL == installed else {
            throw ViewerError("Open the copy in Applications to install updates.")
        }
        var running: SecCode?
        var source: SecStaticCode?
        var rule: SecRequirement?
        guard SecCodeCopySelf([], &running) == errSecSuccess, let running,
              SecCodeCopyStaticCode(running, [], &source) == errSecSuccess, let source,
              SecCodeCopyDesignatedRequirement(source, [], &rule) == errSecSuccess, let rule else {
            throw ViewerError("Cannot verify the running viewer.")
        }
        let current = try verify(installed, using: rule)
        let newer = try verify(candidate, using: rule)
        guard newer > current else { throw ViewerError("Select a newer build of TailRemote Client.") }
        let files = FileManager.default
        let folder = installed.deletingLastPathComponent().appendingPathComponent(".TailRemoteClient-" + UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: folder) }
        let copy = folder.appendingPathComponent(installed.lastPathComponent)
        try files.copyItem(at: candidate, to: copy)
        guard try verify(copy, using: rule) == newer, try verify(installed, using: rule) == current,
              renamex_np(copy.path, installed.path, UInt32(RENAME_SWAP)) == 0 else {
            throw ViewerError("Cannot replace the installed viewer. Check Applications permissions.")
        }
        LSRegisterURL(installed as CFURL, true)
    }
}
