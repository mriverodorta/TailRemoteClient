import TailRoveCore
import Foundation
import CryptoKit
import LocalAuthentication
import Darwin

// Each pairing gets a new Secure Enclave key. The serialized key is a
// device-wrapped handle, never the raw private key or a symmetric key.
struct LANPasscodes: Sendable {
    #if PUBLIC_RELEASE
    private static let namespace = ViewerUpdate.identifier
    #else
    private static let namespace = "local.tailremoteclient.viewer"
    #endif
    static let local = LANPasscodes(directory: URL.applicationSupportDirectory
        .appending(path: namespace + "/LAN Pairings", directoryHint: .isDirectory))
    let directory: URL
    private var files: FileManager { .default }

    private struct Record: Codable {
        let version: Int
        let wrappedKey: Data
        let encapsulatedKey: Data
        let ciphertext: Data
    }

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func file(_ pair: LANPair) -> URL {
        directory.appendingPathComponent(Self.digest(pair.destination) + "." + Self.digest(pair.id) + ".pair")
    }

    func hasRecord(_ pair: LANPair) -> Bool {
        files.fileExists(atPath: file(pair).path)
    }

    private func info(_ pair: LANPair) -> Data {
        Data((Self.namespace + ".lan.v1|" + pair.id).utf8)
    }

    private func context() -> LAContext {
        let context = LAContext()
        context.interactionNotAllowed = true
        return context
    }

    private func open(_ record: Record, for pair: LANPair) throws -> Data {
        guard record.version == 1 else { throw ViewerError("Unknown LAN pairing format.") }
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: record.wrappedKey,
                                                               authenticationContext: context())
        var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: .P256_SHA256_AES_GCM_256,
                                           info: info(pair), encapsulatedKey: record.encapsulatedKey)
        return try recipient.open(record.ciphertext)
    }

    func read(_ pair: LANPair) -> String? {
        guard pair.networkID != nil, let data = try? Data(contentsOf: file(pair)),
              let record = try? JSONDecoder().decode(Record.self, from: data),
              let bytes = try? open(record, for: pair), !bytes.isEmpty else { return nil }
        return String(data: bytes, encoding: .utf8)
    }

    func save(_ passcode: String, for pair: LANPair) throws {
        guard pair.networkID != nil else { return }
        guard !passcode.isEmpty, SecureEnclave.isAvailable,
              let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                           .privateKeyUsage, nil) else {
            throw ViewerError("Cannot protect the LAN passcode on this Mac.")
        }
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access,
                                                                authenticationContext: context())
        var sender = try HPKE.Sender(recipientKey: key.publicKey, ciphersuite: .P256_SHA256_AES_GCM_256,
                                     info: info(pair))
        let bytes = Data(passcode.utf8)
        let record = Record(version: 1, wrappedKey: key.dataRepresentation, encapsulatedKey: sender.encapsulatedKey,
                            ciphertext: try sender.seal(bytes))
        // Verify the wrapped key before replacing a previously usable pairing.
        guard try open(record, for: pair) == bytes else { throw ViewerError("LAN pairing verification failed.") }
        let data = try JSONEncoder().encode(record)
        try files.createDirectory(at: directory, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        let attributes = try files.attributesOfItem(atPath: directory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid() else {
            throw ViewerError("Invalid LAN pairing directory.")
        }
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let staging = directory.appendingPathComponent(UUID().uuidString + ".tmp")
        defer { try? files.removeItem(at: staging) }
        try data.write(to: staging, options: .withoutOverwriting)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staging.path)
        guard rename(staging.path, file(pair).path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func forget(_ pair: LANPair) {
        guard pair.networkID != nil else { return }
        _ = unlink(file(pair).path)
    }

    func recordURL(_ pair: LANPair) -> URL { file(pair) }

    func allRecords() throws -> [URL] {
        guard files.fileExists(atPath: directory.path) else { return [] }
        let directoryInfo = try files.attributesOfItem(atPath: directory.path)
        guard directoryInfo[.type] as? FileAttributeType == .typeDirectory,
              (directoryInfo[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid() else {
            throw ViewerError("Invalid LAN pairing directory.")
        }
        return try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).filter {
            guard $0.lastPathComponent.range(of: #"^[0-9a-f]{64}\.[0-9a-f]{64}\.pair$"#, options: .regularExpression) != nil
            else { return false }
            return try files.attributesOfItem(atPath: $0.path)[.type] as? FileAttributeType == .typeRegular
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func removeRecord(_ url: URL) throws {
        guard try allRecords().contains(url), unlink(url.path) == 0 else {
            throw ViewerError("Could not remove this LAN pairing.")
        }
    }

    func records(for destination: String) throws -> [URL] {
        let prefix = Self.digest(destination) + "."
        return try allRecords().filter { $0.lastPathComponent.hasPrefix(prefix) }
    }

    func forgetAll(for destination: String) throws {
        for url in try records(for: destination) {
            guard unlink(url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }
}
