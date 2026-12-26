import TailRoveCore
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
        let folder = files.temporaryDirectory.appendingPathComponent("TailRove-verify-" + UUID().uuidString)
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
        let build = try ViewerUpdate.verify(copy, using: expected)
        guard ViewerUpdate.checkLaunch(copy, build) else { throw ViewerError("Launch check failed") }
        if CommandLine.arguments.count >= 4 {
            let previous = URL(fileURLWithPath: CommandLine.arguments[3], isDirectory: true)
            let sandbox = folder.appendingPathComponent("Fixture.app", isDirectory: true)
            try files.copyItem(at: previous, to: sandbox)
            let baseline = try ViewerUpdate.verify(sandbox, using: expected)
            guard baseline < build else { throw ViewerError("Expected an older fixture") }
            let recovery = ViewerUpdate.recovery(sandbox, build: build)
            let extra = recovery.appendingPathComponent("unrelated")
            var launched = false
            do {
                try ViewerUpdate.replace(copy, at: sandbox, using: expected) { _, _ in
                    launched = true
                    try? Data([7]).write(to: extra, options: .withoutOverwriting)
                    return false
                }
                throw ViewerError("Failed launch accepted")
            } catch let error as ViewerError where error.message.contains("undone") {}
            guard launched, try ViewerUpdate.verify(sandbox, using: expected) == baseline else {
                throw ViewerError("Rollback did not restore the original build")
            }
            guard (try? Data(contentsOf: extra)) == Data([7]),
                  !files.fileExists(atPath: recovery.appendingPathComponent(sandbox.lastPathComponent).path) else {
                throw ViewerError("Rollback removed unrelated files or left the failed candidate behind")
            }
            try files.removeItem(at: extra)
            try files.removeItem(at: recovery)
            try ViewerUpdate.replace(copy, at: sandbox, using: expected, launch: ViewerUpdate.checkLaunch)
            let backup = ViewerUpdate.recovery(sandbox, build: build)
            guard try ViewerUpdate.verify(backup.appendingPathComponent(sandbox.lastPathComponent), using: expected) == baseline,
                  try ViewerUpdate.verify(sandbox, using: expected) == build else {
                throw ViewerError("Recovery bundle missing")
            }
            if CommandLine.arguments.count == 5 {
                // Confirm a second consecutive install without launching the intermediate app.
                let first = URL(fileURLWithPath: CommandLine.arguments[4], isDirectory: true)
                let chain = folder.appendingPathComponent("Chain", isDirectory: true)
                try files.createDirectory(at: chain, withIntermediateDirectories: false)
                let target = chain.appendingPathComponent("Fixture.app")
                try files.copyItem(at: first, to: target)
                try ViewerUpdate.replace(previous, at: target, using: expected, launch: ViewerUpdate.checkLaunch)
                try ViewerUpdate.replace(copy, at: target, using: expected, launch: ViewerUpdate.checkLaunch)
                let prior = ViewerUpdate.recovery(target, build: baseline)
                let latest = ViewerUpdate.recovery(target, build: build)
                let unrelated = prior.appendingPathComponent("unrelated")
                try Data([1]).write(to: unrelated)
                try ViewerUpdate.confirm(target, build: build, using: expected)
                guard !files.fileExists(atPath: prior.appendingPathComponent("Fixture.app").path),
                      files.fileExists(atPath: unrelated.path), !files.fileExists(atPath: latest.path),
                      try ViewerUpdate.verify(target, using: expected) == build else {
                    throw ViewerError("Consecutive update cleanup failed")
                }
                print("Consecutive private updates and unrelated file preservation passed")
            }
            try ViewerUpdate.confirm(sandbox, build: build, using: expected)
            guard !files.fileExists(atPath: backup.path) else { throw ViewerError("Recovery bundle left behind") }
            print("Signed rollback, fresh launch and verified backup cleanup passed")
        }
        let file = copy.appendingPathComponent("Contents/Resources/AppIcon.icns")
        try Data([0]).write(to: file, options: .atomic)
        guard (try? ViewerUpdate.verify(copy, using: expected)) == nil else {
            throw ViewerError("Modified signed resource accepted")
        }
        print("Private package, viewer identity and tampered resource rejection passed")
    }
}
