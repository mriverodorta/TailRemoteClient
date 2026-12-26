import TailRoveCore
import Foundation
import Security

// Release smoke test. Always use a disposable copy of the older viewer.
@main enum HostedUpdate {
    static func main() async {
        do { try await check() }
        catch {
            print("Hosted update failed. " + error.localizedDescription)
            exit(1)
        }
    }

    static func check() async throws {
        let args = CommandLine.arguments
        guard args.count == 5 else { throw ViewerError("Expected baseline app, current version, target version and requirement.") }
        let app = URL(fileURLWithPath: args[1], isDirectory: true)
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(args[4] as CFString, [], &requirement) == errSecSuccess,
              let requirement else { throw ViewerError("Invalid signing requirement.") }
        let original = try ViewerUpdate.verify(app, using: requirement)
        guard try ReleaseImage.version(at: app) == args[2],
              let release = try await GitHubRelease.check(current: args[2]), release.version == args[3] else {
            throw ViewerError("Check the baseline and the version currently offered by GitHub.")
        }
        let data = try await release.download()
        let image = try ReleaseImage.stage(data, for: release, installed: app, rule: requirement)
        let result = try ViewerUpdate.verify(image.candidate, using: requirement)
        try ViewerUpdate.replace(image.candidate, at: app, using: requirement, launch: ViewerUpdate.checkLaunch)
        guard result > original, try ViewerUpdate.verify(app, using: requirement) == result,
              try ReleaseImage.version(at: app) == args[3] else { throw ViewerError("Unexpected installed version.") }
        try ViewerUpdate.confirm(app, build: result, using: requirement)
        print("GitHub update verified: " + args[2] + " → " + args[3])
    }
}
