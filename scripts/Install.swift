import TailRoveCore
import CoreServices
import Foundation
import Security

@main enum Install {
    static func main() {
        do {
            let source = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            var rule: SecRequirement?
            guard SecRequirementCreateWithString(CommandLine.arguments[2] as CFString, [], &rule) == errSecSuccess,
                  let rule else { throw ViewerError("Invalid signing requirement") }
            let canonical = ViewerUpdate.installed
            let legacy = canonical.deletingLastPathComponent().appendingPathComponent("TailRemote Client.app", isDirectory: true)
            // Keep a signed development installation in place. Never overwrite a public copy.
            let destination = !FileManager.default.fileExists(atPath: canonical.path) &&
                (try? ViewerUpdate.verify(legacy, using: rule)) != nil ? legacy : canonical
            try ViewerUpdate.replace(source, at: destination, using: rule, launch: ViewerUpdate.checkLaunch)
            LSRegisterURL(destination as CFURL, true)
            print("Installed " + destination.path)
        } catch {
            fputs("Could not install viewer. " + error.localizedDescription + "\n", stderr)
            exit(1)
        }
    }
}
