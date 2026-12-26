import TailRoveCore
import Foundation
import CryptoKit

// The build launches this check twice, so no in-memory key survives between
// writing and opening a record. Never touch a real user's pairing directory.
@main struct PasscodeTests {
    static func main() throws {
        if ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true", !SecureEnclave.isAvailable {
            print("Hosted runner has no Secure Enclave. Run private pairing checks on real hardware.")
            return
        }
        let files = FileManager.default
        let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        precondition(directory.standardizedFileURL != LANPasscodes.local.directory.standardizedFileURL)
        let store = LANPasscodes(directory: directory)
        let network = LocalSubnet(interface: "en0", address: 0x0a000001, mask: 0xffffff00)
        let lan = LANAddress("10.0.0.2", port: 7444, networks: [network])!
        let host = try Endpoint("studio.example.ts.net")
        let pair = LANPair(address: lan, tail: host, networkID: "example network A")
        let second = LANPair(address: lan, tail: host, networkID: "example network B")
        let direct = LANPair(address: lan, tail: nil, networkID: pair.networkID)
        let unknown = LANPair(address: lan, tail: host, networkID: nil)
        let sample = "synthetic pairing value 2026 🌿"
        func entries() throws -> [URL] {
            try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        }
        func mode(_ item: URL) throws -> Int {
            try files.attributesOfItem(atPath: item.path)[.posixPermissions] as! Int
        }
        if CommandLine.arguments[1] == "save" {
            precondition(!files.fileExists(atPath: directory.path))
            try store.save(sample, for: unknown)
            precondition(!files.fileExists(atPath: directory.path))
            try store.save(sample, for: pair)
            return
        }
        let items = try entries()
        let dirMode = try mode(directory)
        let fileMode = try mode(items[0])
        precondition(items.count == 1 && dirMode == 0o700 && fileMode == 0o600)
        let url = items[0], bytes = try Data(contentsOf: url)
        precondition(!String(decoding: bytes, as: UTF8.self).contains(sample))
        precondition(!url.lastPathComponent.contains("studio"))
        precondition(store.read(pair) == sample && store.read(second) == nil)
        precondition(store.read(unknown) == nil && store.read(direct) == nil)
        try store.save("second", for: second)
        let other = try entries().first { $0 != url }!
        try bytes.write(to: other)
        precondition(store.read(second) == nil, "Copied pairing opened on another network")
        var record = try JSONSerialization.jsonObject(with: bytes) as! [String: Any]
        var ciphertext = Data(base64Encoded: record["ciphertext"] as! String)!
        ciphertext[0] ^= 1
        record["ciphertext"] = ciphertext.base64EncodedString()
        try JSONSerialization.data(withJSONObject: record).write(to: url)
        precondition(store.read(pair) == nil, "Damaged pairing opened")
        try store.save("rotated", for: pair)
        precondition(store.read(pair) == "rotated")
        try store.save(sample, for: direct)
        try store.forgetAll(for: pair.destination)
        precondition(store.read(pair) == nil && store.read(direct) == sample)
        let listed = try store.allRecords()
        precondition(listed == [store.recordURL(direct)])
        let sibling = directory.appendingPathComponent("unrelated")
        try Data().write(to: sibling)
        precondition((try? store.removeRecord(sibling)) == nil)
        try files.removeItem(at: sibling)
        try store.removeRecord(listed[0])
        let remaining = try entries()
        precondition(remaining.isEmpty)
        print("Encrypted LAN pairing across processes, file permissions, network binding, corruption, replacement and removal passed")
    }
}
