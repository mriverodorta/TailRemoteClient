import TailRoveCore
import Foundation
import Security
import CryptoKit

// Exercise the shipping disk-image path on a disposable, locally signed installation.
@main enum ImageChecks {
    static func main() throws {
        let baseline = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
        let version = CommandLine.arguments[3]
        var rule: SecRequirement?
        guard SecRequirementCreateWithString(CommandLine.arguments[4] as CFString, [], &rule) == errSecSuccess,
              let rule else { throw ViewerError("Invalid verification requirement") }
        let previous = try ViewerUpdate.verify(baseline, using: rule)
        func stage(_ bytes: Data, _ tag: String) throws -> ReleaseImage {
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let release = GitHubRelease(version: tag, notes: "", size: bytes.count, digest: digest)
            return try ReleaseImage.stage(bytes, for: release, installed: baseline, rule: rule)
        }
        var altered = data
        altered[4096] ^= 1
        guard (try? stage(altered, version)) == nil, (try? stage(data, "99.99.99")) == nil else {
            throw ViewerError("Accepted altered download or mismatched version")
        }
        let temp: URL
        do {
            let copy = try stage(data, version)
            temp = copy.candidate
            guard try ViewerUpdate.verify(baseline, using: rule) == previous,
                  try ViewerUpdate.verify(temp, using: rule) > previous else { throw ViewerError("Staging changed the installed viewer") }
            withExtendedLifetime(copy) {}
        }
        guard !FileManager.default.fileExists(atPath: temp.path) else { throw ViewerError("Cancelled update left files") }
        let copy = try stage(data, version)
        try ViewerUpdate.replace(copy.candidate, at: baseline, using: rule, launch: ViewerUpdate.checkLaunch)
        let installed = try ViewerUpdate.verify(baseline, using: rule)
        guard installed > previous else { throw ViewerError("No update installed") }
        try ViewerUpdate.confirm(baseline, build: installed, using: rule)
        print("Signed DMG, tamper rejection, version match, deferred staging, cancellation and launch passed")
    }
}
