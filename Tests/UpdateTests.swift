import Foundation
import Security

// Only use a disposable unpacked package. Never modify an installed app.
@main enum UpdateChecks {
    static func main() {
        do { try check() } catch {
            fputs("Package check failed. \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    static func check() throws {
        let url = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("TailRemoteClient-verify-" + UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: folder) }
        let copy = folder.appendingPathComponent("Copy.app")
        try files.copyItem(at: url, to: copy)
        func rule(_ text: String) throws -> SecRequirement {
            var requirement: SecRequirement?
            guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
                  let requirement else { throw ViewerError("Invalid test requirement") }
            return requirement
        }
        let expected = try rule(CommandLine.arguments[2])
        let wrong = try rule("identifier \"invalid.viewer\"")
        guard try ViewerUpdate.verify(copy, using: expected) > 0,
              (try? ViewerUpdate.verify(copy, using: wrong)) == nil else {
            throw ViewerError("Unexpected signing identity accepted")
        }
        let file = copy.appendingPathComponent("Contents/Resources/AppIcon.icns")
        try Data([0]).write(to: file, options: .atomic)
        guard (try? ViewerUpdate.verify(copy, using: expected)) == nil else {
            throw ViewerError("Modified signed resource accepted")
        }
        print("Private package, viewer identity and tampered resource rejection passed")
    }
}
