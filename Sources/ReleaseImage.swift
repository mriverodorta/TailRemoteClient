import TailRoveCore
import Foundation
import Security

/// Owns a verified, private copy until normal quit or cancellation.
final class ReleaseImage: Sendable {
    let candidate: URL
    let version: String
    private let directory: URL

    private init(directory: URL, version: String) {
        self.directory = directory
        self.version = version
        candidate = directory.appendingPathComponent("TailRove.app")
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func install() throws {
        // The user may have installed a different build while this one was staged.
        guard try Self.version(at: candidate) == version else { throw ViewerError("Staged version changed.") }
        try Self.requireNewer(version, installed: ViewerUpdate.installed)
        try ViewerUpdate.install(candidate)
    }

    private static func requireNewer(_ version: String, installed: URL) throws {
        #if PUBLIC_RELEASE
        guard let before = ReleaseVersion(try Self.version(at: installed)),
              let after = ReleaseVersion(version), before < after else {
            throw ViewerError("The installed version or the staged update changed. Check again.")
        }
        #endif
        // Private builds can share a marketing version. ViewerUpdate always
        // requires a newer signed build timestamp immediately before swapping.
    }

    static func manual(_ source: URL) throws -> ReleaseImage {
        let installed = ViewerUpdate.installed
        guard Bundle.main.bundleURL.standardizedFileURL == installed else {
            throw ViewerError("Open TailRove from Applications to install an update.")
        }
        let rule = try ViewerUpdate.runningRule()
        let current = try ViewerUpdate.verify(installed, using: rule)
        let build = try ViewerUpdate.verify(source, using: rule)
        guard build > current else { throw ViewerError("Choose a newer signed build.") }
        let version = try version(at: source)
        try requireNewer(version, installed: installed)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TailRove-update-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        let staged = ReleaseImage(directory: directory, version: version)
        try FileManager.default.copyItem(at: source, to: staged.candidate)
        guard try ViewerUpdate.verify(staged.candidate, using: rule) == build,
              try Self.version(at: staged.candidate) == version else { throw ViewerError("The selected app changed.") }
        return staged
    }

    static func prepare(_ data: Data, for release: GitHubRelease) throws -> ReleaseImage {
        guard Bundle.main.bundleURL.standardizedFileURL == ViewerUpdate.installed else {
            throw ViewerError("Open TailRove from Applications to install an update.")
        }
        return try stage(data, for: release, installed: ViewerUpdate.installed, rule: ViewerUpdate.runningRule())
    }

    static func stage(_ data: Data, for release: GitHubRelease, installed: URL,
                      rule: SecRequirement) throws -> ReleaseImage {
        try release.validate(data)
        let current = try ViewerUpdate.verify(installed, using: rule)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TailRove-update-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let staged = ReleaseImage(directory: directory, version: release.version)
        let image = directory.appendingPathComponent("Release.dmg")
        let volume = directory.appendingPathComponent("Volume")
        try data.write(to: image, options: .withoutOverwriting)
        // The checksum comes from GitHub. Independently authenticate the image before mounting.
        try authenticate(image, against: installed)
        try disk(["attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", volume.path, image.path])
        do {
            let canonical = volume.appendingPathComponent("TailRove.app")
            let legacy = volume.appendingPathComponent("TailRemote Client.app")
            let bundles = [canonical, legacy].filter { FileManager.default.fileExists(atPath: $0.path) }
            guard bundles.count == 1, try bundles[0].resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false
            else { throw ViewerError("The disk image must contain exactly one signed viewer.") }
            try FileManager.default.copyItem(at: bundles[0], to: staged.candidate)
            try disk(["detach", volume.path])
        } catch {
            try? disk(["detach", volume.path])
            throw error
        }
        try FileManager.default.removeItem(at: image)
        guard try ViewerUpdate.verify(staged.candidate, using: rule) > current,
              try version(at: staged.candidate) == release.version,
              let previous = ReleaseVersion(try version(at: installed)), let next = ReleaseVersion(release.version),
              previous < next else { throw ViewerError("The signed app does not match a newer release.") }
        return staged
    }

    static func version(at url: URL) throws -> String {
        let data = try Data(contentsOf: url.appendingPathComponent("Contents/Info.plist"))
        let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        let value = info?["ViewerReleaseVersion"] as? String ?? info?["CFBundleShortVersionString"] as? String ?? ""
        return value == "0.1" ? "0.1.0" : value
    }

    private static func authenticate(_ image: URL, against installed: URL) throws {
        func signer(_ url: URL, _ identifier: String) throws -> Data {
            var code: SecStaticCode?
            var detail: CFDictionary?
            guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
                  SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess,
                  SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &detail) == errSecSuccess,
                  let info = detail as? [String: Any], info[kSecCodeInfoIdentifier as String] as? String == identifier,
                  let chain = info[kSecCodeInfoCertificates as String] as? [SecCertificate], let leaf = chain.first
            else { throw ViewerError("The update signature is missing or invalid.") }
            return SecCertificateCopyData(leaf) as Data
        }
        guard try signer(installed, ViewerUpdate.identifier) == signer(image, ViewerUpdate.identifier + ".release")
        else { throw ViewerError("This release uses another signing identity. If you built from source, rebuild locally.") }
    }

    private static func disk(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = [arguments[0], "-quiet"] + arguments.dropFirst()
        process.standardInput = FileHandle.nullDevice
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        try process.run()
        guard ended.wait(timeout: .now() + 60) == .success else {
            if process.isRunning { process.terminate() }
            throw ViewerError("The disk image operation timed out.")
        }
        guard process.terminationStatus == 0 else { throw ViewerError("macOS could not open or eject the signed disk image.") }
    }
}
