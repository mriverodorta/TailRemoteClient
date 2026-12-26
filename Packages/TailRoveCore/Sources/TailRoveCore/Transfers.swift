import Foundation

public struct RemoteFile: Equatable, Sendable {
    public init(name: String, token: String, size: Int64) { self.name = name; self.token = token; self.size = size }
    public let name, token: String
    public let size: Int64

    public static func safe(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && name.utf8.count <= 255 &&
        !name.contains("/") && !name.contains("\\") && !name.contains(":") &&
        !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }
    }

    public static func decode(_ packet: Data) -> [Self]? {
        guard packet.count <= 65536, packet.first == 0x13 else { return nil }
        var rest = packet.dropFirst()
        func read<T: FixedWidthInteger>(_ type: T.Type) -> T? {
            let width = MemoryLayout<T>.size
            guard rest.count >= width else { return nil }
            defer { rest = rest.dropFirst(width) }
            return T(littleEndian: rest.withUnsafeBytes { $0.loadUnaligned(as: type) })
        }
        func string() -> String? {
            guard let length = read(UInt16.self), length > 0, length <= rest.count else { return nil }
            defer { rest = rest.dropFirst(Int(length)) }
            return String(data: rest.prefix(Int(length)), encoding: .utf8)
        }
        guard let count = read(UInt16.self), (1...16).contains(count) else { return nil }
        var result = [Self]()
        var remaining = Int64.max
        for _ in 0..<count {
            guard let size = read(Int64.self), size > 0, size <= remaining,
                  let token = string(), UUID(uuidString: token) != nil,
                  let name = string(), safe(name) else { return nil }
            remaining -= size
            result.append(Self(name: name, token: token, size: size))
        }
        return rest.isEmpty ? result : nil
    }
}

public struct DropPoint: Encodable, Sendable {
    public let x, y: Double
    public let display: String
    public init(_ point: Point, display: String) {
        x = Double(point.x) / 65535
        y = Double(point.y) / 65535
        self.display = display
    }
}

public struct TransferDestination: Decodable, Equatable, Sendable {
    public enum CodingKeys: String, CodingKey { case kind, path, appName = "label" }
    public init(kind: String, path: String? = nil, appName: String? = nil) {
        self.kind = kind
        self.path = path
        self.appName = appName
    }
    public let kind: String
    public var path: String?
    public var appName: String?
    public var validApp: Bool {
        guard kind == "app", let appName else { return false }
        return RemoteFile.safe(appName)
    }
    public static let downloads = Self(kind: "downloads")
    public static let clipboard = Self(kind: "clipboard")
    public var label: String {
        switch kind {
        case "folder": return path ?? "Downloads"
        case "desktop": return "Desktop"
        case "app": return appName ?? "Application"
        case "clipboard": return "the remote clipboard"
        default: return "Downloads"
        }
    }
}
