import Foundation

extension Site {
    /// A CatVod JavaScript spider that runs on its own: it hands the host a spider object
    /// (`__JS_SPIDER__`, `__jsEvalReturn` or a default export) with the usual methods. A drpy rule
    /// (`var rule = {...}`) needs a drpy engine beside it and is not one.
    static func isJavaScriptSpider(_ data: Data) -> Bool {
        guard !data.starts(with: Data("PK".utf8)) else { return false }
        let text = String(decoding: data.prefix(512 * 1024), as: UTF8.self)
        guard let first = text.first(where: { !$0.isWhitespace && $0 != "\u{FEFF}" }), first != "<", first != "{", first != "[" else { return false }
        return text.contains(#/__JS_SPIDER__|__jsEvalReturn|export[ \t]+default/#) && text.contains(#/\b(detail|category|homeContent|detailContent)\b/#)
    }

    /// The name a Python spider gives itself in `getName`, when it returns a plain string.
    static func pythonSpiderName(_ data: Data) -> String? {
        let text = String(decoding: data.prefix(512 * 1024), as: UTF8.self)
        guard let match = text.firstMatch(of: #/def[ \t]+getName[ \t]*\([ \t]*self[ \t]*\)[ \t]*:\s*return[ \t]+["']([^"'\n]{1,40})["']/#) else { return nil }
        let name = String(match.1).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }
}

extension Subscription {
    /// A lone spider added by its own address (`singleSpider`): the subscription's file is the script its source runs.
    var isSingleSpider: Bool { sites.count == 1 && sites[0].api == origin.absoluteString && raw["spider"] == nil }
    /// A lone spider script, a Python `base.spider` class or a CatVod JavaScript spider, added as
    /// a subscription of its own that holds just that source, as a TVBox configuration would list
    /// it: type 3, with the script's address as its api. Nil when `data` is neither.
    public static func singleSpider(_ data: Data, origin: URL) -> Subscription? {
        let runtime: SourceRuntime
        if Site.sniffedRuntime(data) == .python { runtime = .python }
        else if Site.isJavaScriptSpider(data) { runtime = .javascript }
        else { return nil }
        let file = origin.deletingPathExtension().lastPathComponent
        let key = file.isEmpty || file == "/" ? "spider" : file
        let name = (runtime == .python ? Site.pythonSpiderName(data) : nil) ?? key
        let api = origin.absoluteString
        let raw: [String: JSONValue] = ["key": .string(key), "name": .string(name), "type": .number(3), "api": .string(api),
                                        "searchable": .number(1), "quickSearch": .number(1), "filterable": .number(1)]
        var site = Site(key: key, name: name, type: 3, api: api, raw: raw)
        // An address that names no `.py` or `.js` file runs as what its content showed.
        if site.runtime != runtime { site.detectedRuntime = runtime }
        return Subscription(origin: origin, importedAt: Date(), sites: [site], lives: [], raw: ["sites": .array([.object(raw)])])
    }
}

/// Spiders and subscriptions the viewer added from a file on this device. Each is copied into the
/// app's storage and gets an address on a reserved host (`.invalid` never resolves, RFC 2606), so
/// subscriptions, sources and the script hosts read it as they read a download, and the address
/// stays the same when an update moves the app's container.
public enum ImportedFiles {
    static let host = "files.yingxia.invalid"
    static var directory: URL {
        #if os(tvOS)
        URL.cachesDirectory.appending(path: "ImportedFiles", directoryHint: .isDirectory)
        #else
        URL.applicationSupportDirectory.appending(path: "ImportedFiles", directoryHint: .isDirectory)
        #endif
    }

    /// A bounded Python file is inspected without running the script.
    public struct PhonePythonFile: Sendable {
        public static let sizeLimit = 50_000_000
        public let name: String
        fileprivate let data: Data
        public let subscription: Subscription

        public static let batchLimit = 10

        public static func accepts(name: String) -> Bool {
            name.utf8.count <= 200 && !name.hasPrefix(".") && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
                && name.lowercased().hasSuffix(".py") && name.count > 3
                && name.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:%").union(.controlCharacters)) == nil
        }

        public init?(name: String, data: Data) {
            guard (1...Self.sizeLimit).contains(data.count), Self.accepts(name: name),
                  let text = String(data: data, encoding: .utf8), !text.contains("\u{0000}"),
                  let first = text.first(where: { !$0.isWhitespace && $0 != "\u{FEFF}" }),
                  first != "<", first != "{", first != "[",
                  Site.sniffedRuntime(data) == .python,
                  let subscription = Subscription.singleSpider(data, origin: ImportedFiles.address(name)),
                  subscription.sites.first?.runtime == .python else { return nil }
            self.name = name; self.data = data; self.subscription = subscription
        }
    }

    /// One HTTP body written in bounded chunks. The listener serializes access to this writer.
    public final class PhonePythonBody {
        public enum Failure: Error { case size, storage }
        private let length: Int
        private var received = 0
        private var handle: FileHandle?
        private let folder: URL
        public let url: URL

        public init(length: Int, directory: URL = FileManager.default.temporaryDirectory) throws {
            guard (1...PhonePythonFile.sizeLimit).contains(length) else { throw Failure.size }
            self.length = length
            folder = directory.appending(path: "xi-python-body-" + UUID().uuidString, directoryHint: .isDirectory)
            url = folder.appending(path: "body")
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw Failure.storage }
                handle = try FileHandle(forWritingTo: url)
            } catch { discard(); throw error }
        }

        public func append(_ data: Data) throws {
            guard let handle, data.count <= length - received else { throw Failure.size }
            try handle.write(contentsOf: data)
            received += data.count
        }

        public var isComplete: Bool { received == length }

        public func seal() throws {
            guard let handle, isComplete else { throw Failure.size }
            try handle.close(); self.handle = nil
        }

        public func discard() {
            try? handle?.close(); handle = nil
            try? FileManager.default.removeItem(at: folder)
        }

        deinit { discard() }
    }

    /// A validated phone upload staged until the viewer confirms it. The display name and script metadata are
    /// retained without keeping the body of every file in memory. The staging location is generated by the app.
    public struct StagedPhonePythonFile {
        public let subscription: Subscription
        fileprivate let name: String
        fileprivate let url: URL
    }

    public static func stagePhonePythonFile(_ file: PhonePythonFile, in staging: URL, adopting body: URL? = nil) throws -> StagedPhonePythonFile {
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let url = staging.appending(path: UUID().uuidString)
        if let body { try FileManager.default.moveItem(at: body, to: url) }
        else { try file.data.write(to: url, options: .withoutOverwriting) }
        return StagedPhonePythonFile(subscription: file.subscription, name: file.name, url: url)
    }

    public static func phonePythonFileExists(_ file: PhonePythonFile) -> Bool {
        FileManager.default.fileExists(atPath: directory.appending(path: file.name).path)
    }

    /// Same imported-file store as the document picker; moving a staged upload never replaces an existing file.
    public static func add(_ file: StagedPhonePythonFile) throws {
        try writePhonePythonFile(file, to: directory)
    }

    static func writePhonePythonFile(_ file: StagedPhonePythonFile, to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: file.url, to: directory.appending(path: file.name))
    }

    /// Copies a picked file in, replacing an earlier copy of the same name, and returns its address.
    public static func add(_ file: URL) throws -> URL {
        let name = file.lastPathComponent.replacingOccurrences(of: "/", with: "_").trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        guard !name.isEmpty else { throw TVError.invalidURL }
        let data = try read(file)
        guard data.count <= 20_000_000 else { throw TVError.unsupported(L10n.text("The playlist exceeds 20 MB. Use a smaller subscription.")) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appending(path: name), options: .atomic)
        return address(name)
    }

    /// Reads a picked or opened file through a file coordinator, which first downloads an iCloud Drive file
    /// that is only a placeholder on this device; a plain read fails on those.
    public static func read(_ file: URL) throws -> Data {
        var coordination: NSError?
        var result: Result<Data, Error> = .failure(TVError.invalidURL)
        NSFileCoordinator().coordinate(readingItemAt: file, options: .withoutChanges, error: &coordination) { url in
            result = Result { try Data(contentsOf: url) }
        }
        if let coordination { throw coordination }
        return try result.get()
    }

    /// Deletes the copy behind an address on the reserved host; any other address is left alone.
    public static func remove(_ address: String) {
        guard let url = URL(string: address), let file = file(for: url) else { return }
        try? FileManager.default.removeItem(at: file)
    }

    public static func isImported(_ address: String) -> Bool { URL(string: address)?.host()?.lowercased() == host }

    static func address(_ name: String) -> URL {
        var components = URLComponents()
        components.scheme = "https"; components.host = host; components.path = "/" + name
        return components.url!
    }

    /// The copy behind an address on the reserved host: one file, straight in the folder.
    static func file(for url: URL) -> URL? {
        guard url.host()?.lowercased() == host else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count == 1, let name = parts.first, !name.hasPrefix(".") else { return directory.appending(path: ".missing") }
        return directory.appending(path: name)
    }

    /// What an address on the reserved host holds; nil for every other address, which loads as usual.
    static func data(at url: URL) throws -> Data? {
        guard let file = file(for: url) else { return nil }
        guard let data = try? Data(contentsOf: file) else {
            // A config added as a file can name files beside it (`./py/x.py`), and only the config itself was added.
            // That isn't a file from another device, so it says what is missing instead.
            guard url.pathComponents.filter({ $0 != "/" }).count > 1 else { throw TVError.unsupported(missingMessage) }
            throw TVError.unsupported(L10n.text("This source needs %@, a file next to its config. Only the config file itself was added, so add the config by its web address instead.", "." + url.path(percentEncoded: false)))
        }
        return data
    }

    /// What a file's address says when its copy isn't here. The subscription list follows the viewer to their other
    /// devices through iCloud, and a file's copy only when it is small (`syncedTexts`, #1235), so this is nearly always a
    /// large file, or one still on its way, added on another device (#842).
    public static var missingMessage: String {
        L10n.text("This file hasn't reached this device. A small file added on another device syncs through iCloud; for a large one, use a web address instead.")
    }

    /// An address on the reserved host whose copy isn't on this device.
    public static func isMissing(_ address: String) -> Bool {
        guard let url = URL(string: address), let file = file(for: url) else { return false }
        return !FileManager.default.fileExists(atPath: file.path)
    }
}
