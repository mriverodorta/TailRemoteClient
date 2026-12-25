import Foundation
import CryptoKit

struct ReleaseVersion: Comparable, Sendable {
    let numbers: [Int]
    let candidate: Int?
    init?(_ text: String) {
        let pieces = text.components(separatedBy: "-rc.")
        guard pieces.count <= 2 else { return nil }
        if pieces.count == 2 {
            guard let n = Int(pieces[1]), n > 0, String(n) == pieces[1] else { return nil }
            candidate = n
        } else { candidate = nil }
        let fields = pieces[0].split(separator: ".", omittingEmptySubsequences: false)
        let values = fields.compactMap { Int($0) }
        guard fields.count == 3, values.count == 3, values.allSatisfy({ $0 >= 0 }),
              values.map(String.init).joined(separator: ".") == pieces[0] else { return nil }
        numbers = values
    }
    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.numbers != rhs.numbers { return lhs.numbers.lexicographicallyPrecedes(rhs.numbers) }
        guard let left = lhs.candidate else { return false }
        return rhs.candidate.map { left < $0 } ?? true
    }
}

enum ReleaseSchedule {
    static func due(current: String, checked: String?, last: TimeInterval, now: TimeInterval) -> Bool {
        current != checked || now < last || now - last >= 86_400
    }
}

struct GitHubRelease: Sendable {
    static let repository = "mriverodorta/TailRemoteClient"
    static let latest = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
    static let candidates = URL(string: "https://api.github.com/repos/\(repository)/releases?per_page=30")!
    static let installed = Bundle.main.object(forInfoDictionaryKey: "ViewerReleaseVersion") as? String
        ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    static var source: URL {
        #if PUBLIC_RELEASE
        return URL(string: "https://github.com/\(repository)/tree/v\(installed)")!
        #else
        return URL(string: "https://github.com/\(repository)")!
        #endif
    }
    let version: String
    let notes: String
    let size: Int
    let digest: String
    var page: URL { URL(string: "https://github.com/\(Self.repository)/releases/tag/v\(version)")! }
    var image: URL { URL(string: Self.location(version))! }

    static func location(_ version: String) -> String {
        "https://github.com/\(repository)/releases/download/v\(version)/TailRemoteClient-\(version)-arm64.dmg"
    }

    private struct Response: Decodable {
        struct Asset: Decodable {
            let browser_download_url: String
            let size: Int
            let digest: String?
            let state: String
        }
        let tag_name: String
        let draft, prerelease: Bool
        let body: String?
        let assets: [Asset]
    }

    static func parse(_ data: Data, current: String) throws -> Self? {
        guard let local = ReleaseVersion(current) else { throw ViewerError("Unrecognized installed version.") }
        let decoder = JSONDecoder()
        if local.candidate != nil {
            // Candidates follow only their own release train through its final release.
            let results = try decoder.decode([Response].self, from: data)
            let offers = results.compactMap { response -> (ReleaseVersion, Response)? in
                guard !response.draft, response.tag_name.hasPrefix("v"),
                      let remote = ReleaseVersion(String(response.tag_name.dropFirst())),
                      remote.numbers == local.numbers, response.prerelease == (remote.candidate != nil),
                      remote > local else { return nil }
                return (remote, response)
            }
            guard let newest = offers.max(by: { $0.0 < $1.0 }) else { return nil }
            return try validated(newest.1)
        }
        let response = try decoder.decode(Response.self, from: data)
        guard !response.draft, !response.prerelease else { return nil }
        guard response.tag_name.hasPrefix("v"), let remote = ReleaseVersion(String(response.tag_name.dropFirst())),
              remote.candidate == nil else { throw ViewerError("Unrecognized release version.") }
        guard remote > local else { return nil }
        return try validated(response)
    }

    private static func validated(_ response: Response) throws -> Self {
        let text = String(response.tag_name.dropFirst())
        let matches = response.assets.filter { $0.browser_download_url == location(text) && $0.state == "uploaded" }
        guard matches.count == 1, let asset = matches.first, (1...64*1024*1024).contains(asset.size),
              let digest = asset.digest, digest.count == 71, digest.hasPrefix("sha256:"),
              digest.dropFirst(7).allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw ViewerError("This release has no supported Apple silicon download. Check GitHub for details.")
        }
        return Self(version: text, notes: String((response.body ?? "").prefix(6000)),
                    size: asset.size, digest: String(digest.dropFirst(7)).lowercased())
    }

    static func check(current: String = installed) async throws -> Self? {
        let testing = ReleaseVersion(current)?.candidate != nil
        let (data, status) = try await ReleaseRequest.fetch(testing ? candidates : latest, limit: 2 * 1024 * 1024)
        if status == 404 { throw ViewerError("No public release is available on GitHub yet.") }
        guard status == 200 else { throw ViewerError("GitHub could not check for updates (HTTP \(status)). Try again later.") }
        return try parse(data, current: current)
    }

    func validate(_ data: Data) throws {
        guard data.count == size,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest else {
            throw ViewerError("The download did not match the GitHub checksum.")
        }
    }

    var summary: String {
        let lines = notes.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let plain = String(line)
                .replacingOccurrences(of: #"^\s*(#{1,6}|[-*])\s+"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
                .replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return plain.isEmpty ? nil : plain
        }
        return String(lines.prefix(8).joined(separator: "\n").prefix(900))
    }

    func download(progress: (@Sendable (Double) -> Void)? = nil) async throws -> Data {
        let (data, status) = try await ReleaseRequest.fetch(image, limit: size, progress: progress)
        try Task.checkCancellation()
        guard status == 200 else { throw ViewerError("GitHub could not download this release (HTTP \(status)).") }
        try validate(data)
        return data
    }
}

// One request per ephemeral session. URLSession serializes these delegate callbacks.
private final class ReleaseRequest: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let limit: Int
    private let asset: Bool
    private var progress: (@Sendable (Double) -> Void)?
    private var contents = Data()
    private var completion: CheckedContinuation<(Data, Int), Error>?
    private init(_ limit: Int, asset: Bool) { self.limit = limit; self.asset = asset }

    static func fetch(_ url: URL, limit: Int, progress: (@Sendable (Double) -> Void)? = nil) async throws -> (Data, Int) {
        let delegate = ReleaseRequest(limit, asset: url.host == "github.com")
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 120
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        delegate.progress = progress
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { completion in
                delegate.completion = completion
                var request = URLRequest(url: url)
                request.setValue("TailRemoteClient", forHTTPHeaderField: "User-Agent")
                let task = session.dataTask(with: request)
                task.resume()
                if Task.isCancelled { task.cancel() }
            }
        } onCancel: {
            session.getAllTasks { tasks in tasks.forEach { $0.cancel() } }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard asset, let url = request.url, url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil, ["release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(url.host)
        else { completionHandler(nil); return }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard contents.count + data.count <= limit else { dataTask.cancel(); return }
        let before = contents.count * 100 / limit
        contents.append(data)
        if contents.count * 100 / limit != before { progress?(Double(contents.count) / Double(limit)) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { completion = nil }
        if let error { completion?.resume(throwing: error) }
        else { completion?.resume(returning: (contents, (task.response as? HTTPURLResponse)?.statusCode ?? 0)) }
    }
}
