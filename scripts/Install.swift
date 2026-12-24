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
            try ViewerUpdate.replace(source, at: ViewerUpdate.installed, using: rule, launch: ViewerUpdate.checkLaunch)
            LSRegisterURL(ViewerUpdate.installed as CFURL, true)
            print("Installed " + ViewerUpdate.installed.path)
        } catch {
            fputs("Could not install viewer. " + error.localizedDescription + "\n", stderr)
            exit(1)
        }
    }
}
