#if os(tvOS)
import SwiftUI
import Network
import Observation
import Darwin
import TVCore

/// Apple TV has no Files picker. While the "Add from Phone" screen is open, the TV serves one small page on the
/// local network (address with a random token); a phone or computer browser on the same network picks the script
/// file and sends it. The script is held, never run, until the person presses Add on the TV.
@MainActor @Observable final class MusicExtensionReceiver {
    static let sizeLimit = 5_000_000
    private(set) var address: String?
    private(set) var pendingName: String?
    private(set) var note: String?
    private var pendingScript: String?
    private var server: Server?
    var changed: () -> Void = {}

    func start() {
        guard server == nil else { return }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let made = Server(token: token) { [weak self] script in
            await MainActor.run { self?.received(script) ?? false }
        }
        server = made
        Task {
            do {
                let port = try await made.start()
                guard server === made else { return }
                let host = Self.localAddress() ?? "127.0.0.1"
                address = "http://\(host):\(port)/\(token)"
            } catch { note = error.localizedDescription }
        }
    }

    /// Closes the listener and drops anything not yet accepted.
    func stop() {
        server?.stop(); server = nil
        address = nil; pendingName = nil; pendingScript = nil
    }

    private func received(_ script: String) -> Bool {
        guard pendingScript == nil else { return false }
        pendingScript = script
        pendingName = MusicExtension.header(script)["name"] ?? L10n.text("Music Extension")
        note = nil
        return true
    }

    func reject() { pendingScript = nil; pendingName = nil; note = nil }

    func accept(_ model: MusicExtensionsModel) {
        guard let script = pendingScript else { return }
        pendingScript = nil; pendingName = nil
        model.add(script: script)
    }

    nonisolated static func localAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var found: String?
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, let sa = entry.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                let text = String(cString: buffer)
                if String(cString: entry.pointee.ifa_name).hasPrefix("en") { return text }
                found = found ?? text
            }
        }
        return found
    }

    final class Flag: @unchecked Sendable { var done = false }

    /// The listener: GET /token gives the page, POST /token takes the script text. Everything else is 404.
    final class Server: @unchecked Sendable {
        private let token: String
        private let html: String
        private let deliver: @Sendable (String) async -> Bool
        private let deliverPython: (@Sendable (String, URL, Int) async -> String)?
        private let pythonBatch: (@Sendable (String) async -> String)?
        /// A file GET /token/dl serves (backup export, #T592); nil on the receive-only listeners.
        private let download: (name: String, data: Data)?
        private let queue = DispatchQueue(label: "xiplayer.extension.receiver")
        private var listener: NWListener?
        private let lock = NSLock()
        private var open = 0
        // Only the listener queue reads or changes this slot, including timeout and cancellation.
        private var activePython: PythonUpload?
        private var allowedPython: [String: Int] = [:]
        private final class PythonUpload: @unchecked Sendable {
            let key: String
            let length: Int
            let connection: NWConnection
            let body: ImportedFiles.PhonePythonBody
            var sealed = false
            init(key: String, length: Int, connection: NWConnection, body: ImportedFiles.PhonePythonBody) {
                self.key = key; self.length = length; self.connection = connection; self.body = body
            }
        }
        /// Runs after the download's bytes are processed (#T602: the export listener closes the moment it served).
        var onDownloaded: (@Sendable () -> Void)?
        init(token: String, page: String = Server.page, download: (name: String, data: Data)? = nil,
             deliverPython: (@Sendable (String, URL, Int) async -> String)? = nil,
             pythonBatch: (@Sendable (String) async -> String)? = nil,
             deliver: @escaping @Sendable (String) async -> Bool) {
            self.token = token; self.html = page; self.download = download; self.deliver = deliver
            self.deliverPython = deliverPython; self.pythonBatch = pythonBatch
        }

        func start() async throws -> UInt16 {
            let server = try NWListener(using: .tcp)
            listener = server
            server.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            return try await withCheckedThrowingContinuation { continuation in
                let once = NSLock(); let state = Flag()
                server.stateUpdateHandler = { newState in
                    once.lock(); defer { once.unlock() }
                    guard !state.done else { return }
                    switch newState {
                    case .ready: state.done = true; continuation.resume(returning: server.port?.rawValue ?? 0)
                    case .failed(let error): state.done = true; continuation.resume(throwing: error)
                    default: break
                    }
                }
                server.start(queue: queue)
            }
        }

        func stop() {
            listener?.cancel(); listener = nil
            cancelPython()
        }

        func allowPython(_ files: [String: Int]) {
            queue.async { self.allowedPython = files }
        }

        func cancelPython() {
            queue.async {
                self.allowedPython = [:]
                if let upload = self.activePython { self.discardPython(upload, status: nil) }
            }
        }

        private func discardPython(_ upload: PythonUpload, status: String?) {
            guard activePython === upload else { return }
            activePython = nil
            upload.body.discard()
            if let status { finish(upload.connection, status, "text/plain", Data()) }
            else { upload.connection.cancel(); lock.withLock { open -= 1 } }
        }

        private func accept(_ connection: NWConnection) {
            lock.lock(); let busy = open >= 4; if !busy { open += 1 }; lock.unlock()
            guard !busy else { connection.cancel(); return }
            connection.start(queue: queue)
            let uploadStarted = Flag()
            queue.asyncAfter(deadline: .now() + 20) { if !uploadStarted.done { connection.cancel() } }
            read(connection, Data(), uploadStarted: uploadStarted)
        }

        private func finish(_ connection: NWConnection, _ status: String, _ type: String, _ body: Data, extraHeaders: String = "", afterSend: (@Sendable () -> Void)? = nil) {
            var head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\(extraHeaders)\r\n"
            head += ""
            var out = Data(head.utf8); out.append(body)
            connection.send(content: out, completion: .contentProcessed { [weak self] _ in
                connection.cancel()
                self?.lock.lock(); self?.open -= 1; self?.lock.unlock()
                afterSend?()
            })
        }

        private func read(_ connection: NWConnection, _ buffer: Data, uploadStarted: Flag) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
                guard let self else { return }
                var buffer = buffer
                if let data { buffer.append(data) }
                if buffer.count > MusicExtensionReceiver.sizeLimit + 8192 { self.finish(connection, "413 Payload Too Large", "text/plain", Data("too large".utf8)); return }
                if let range = buffer.range(of: Data("\r\n\r\n".utf8)) {
                    let head = String(decoding: buffer[..<range.lowerBound], as: UTF8.self)
                    let lines = head.components(separatedBy: "\r\n")
                    let parts = lines[0].split(separator: " ").map(String.init)
                    let length = lines.dropFirst().compactMap { line -> Int? in
                        let kv = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                        return kv.count == 2 && kv[0].lowercased() == "content-length" ? Int(kv[1]) : nil
                    }.first ?? 0
                    guard parts.count >= 2 else { self.finish(connection, "404 Not Found", "text/plain", Data("not found".utf8)); return }
                    if parts[0] == "GET", parts[1] == "/\(self.token)/dl", let download = self.download {
                        self.finish(connection, "200 OK", "application/json", download.data,
                                    extraHeaders: "Content-Disposition: attachment; filename=\"\(download.name)\"\r\n") { self.onDownloaded?() }
                        return
                    }
                    if parts[0] == "POST", parts[1] == "/\(self.token)/py", let deliverPython = self.deliverPython {
                        let headers = lines.dropFirst().compactMap { line -> (String, String)? in
                            let fields = line.split(separator: ":", maxSplits: 1)
                            guard fields.count == 2 else { return nil }
                            return (fields[0].lowercased(), fields[1].trimmingCharacters(in: .whitespaces))
                        }
                        let lengths = headers.filter { $0.0 == "content-length" }
                        let names = headers.filter { $0.0 == "x-xiplayer-file" }
                        let types = headers.filter { $0.0 == "content-type" }
                        guard head.utf8.count <= 8192, lengths.count == 1,
                              !headers.contains(where: { $0.0 == "transfer-encoding" || $0.0 == "content-encoding" }),
                              types.count == 1, types.first?.1.lowercased() == "application/octet-stream",
                              names.count == 1, let name = names.first?.1, name.utf8.count <= 40 else {
                            self.finish(connection, "400 Bad Request", "text/plain", Data()); return
                        }
                        guard (1...ImportedFiles.PhonePythonFile.sizeLimit).contains(length) else {
                            self.finish(connection, "413 Payload Too Large", "text/plain", Data()); return
                        }
                        let body = buffer[range.upperBound...]
                        guard body.count <= length else {
                            self.finish(connection, "400 Bad Request", "text/plain", Data()); return
                        }
                        let key = name.lowercased()
                        guard self.activePython == nil, self.allowedPython[key] == length else {
                            self.finish(connection, "409 Conflict", "text/plain", Data()); return
                        }
                        do {
                            let writer = try ImportedFiles.PhonePythonBody(length: length)
                            try writer.append(Data(body))
                            let upload = PythonUpload(key: key, length: length, connection: connection, body: writer)
                            self.activePython = upload
                            uploadStarted.done = true
                            self.queue.asyncAfter(deadline: .now() + 120) { [weak self, weak upload] in
                                guard let upload, !upload.sealed else { return }
                                self?.discardPython(upload, status: nil)
                            }
                            self.readPython(upload, complete: complete || error != nil, deliver: deliverPython)
                        } catch { self.finish(connection, "500 Internal Server Error", "text/plain", Data()) }
                        return
                    }
                    if parts[0] == "POST", parts[1] == "/\(self.token)/py-batch", let pythonBatch = self.pythonBatch {
                        guard (1...8192).contains(length) else {
                            self.finish(connection, "413 Payload Too Large", "text/plain", Data()); return
                        }
                        let body = buffer[range.upperBound...]
                        if body.count >= length {
                            guard body.count == length, let text = String(data: body, encoding: .utf8) else {
                                self.finish(connection, "400 Bad Request", "text/plain", Data()); return
                            }
                            Task {
                                let status = await pythonBatch(text)
                                self.finish(connection, status, "text/plain", Data())
                            }
                            return
                        }
                        if complete || error != nil { self.finish(connection, "400 Bad Request", "text/plain", Data()); return }
                        self.read(connection, buffer, uploadStarted: uploadStarted)
                        return
                    }
                    guard parts[1] == "/\(self.token)" else { self.finish(connection, "404 Not Found", "text/plain", Data("not found".utf8)); return }
                    if parts[0] == "GET" { self.finish(connection, "200 OK", "text/html; charset=utf-8", Data(self.html.utf8)); return }
                    guard parts[0] == "POST" else { self.finish(connection, "405 Method Not Allowed", "text/plain", Data("no".utf8)); return }
                    guard length > 0, length <= MusicExtensionReceiver.sizeLimit else { self.finish(connection, "413 Payload Too Large", "text/plain", Data("size".utf8)); return }
                    let body = buffer[range.upperBound...]
                    if body.count >= length {
                        let text = String(data: body.prefix(length), encoding: .utf8)
                        guard let text else { self.finish(connection, "400 Bad Request", "text/plain", Data("not text".utf8)); return }
                        Task {
                            let taken = await self.deliver(text)
                            self.finish(connection, taken ? "200 OK" : "409 Conflict", "text/plain; charset=utf-8", Data((taken ? "OK" : "BUSY").utf8))
                        }
                        return
                    }
                }
                if buffer.range(of: Data("\r\n\r\n".utf8)) == nil, buffer.count > 8192 {
                    self.finish(connection, "431 Request Header Fields Too Large", "text/plain", Data()); return
                }
                if complete || error != nil { connection.cancel(); self.lock.lock(); self.open -= 1; self.lock.unlock(); return }
                self.read(connection, buffer, uploadStarted: uploadStarted)
            }
        }

        private func readPython(_ upload: PythonUpload, complete: Bool,
                                deliver: @escaping @Sendable (String, URL, Int) async -> String) {
            guard activePython === upload else { return }
            if upload.body.isComplete {
                do { try upload.body.seal(); upload.sealed = true }
                catch { discardPython(upload, status: "500 Internal Server Error"); return }
                let key = upload.key, url = upload.body.url, length = upload.length
                Task {
                    let status = await deliver(key, url, length)
                    self.queue.async {
                        guard self.activePython === upload else { return }
                        self.allowedPython.removeValue(forKey: upload.key)
                        self.discardPython(upload, status: status)
                    }
                }
                return
            }
            if complete { discardPython(upload, status: "400 Bad Request"); return }
            upload.connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
                guard let self, self.activePython === upload else { return }
                do { if let data { try upload.body.append(data) } }
                catch ImportedFiles.PhonePythonBody.Failure.size { self.discardPython(upload, status: "400 Bad Request"); return }
                catch { self.discardPython(upload, status: "500 Internal Server Error"); return }
                self.readPython(upload, complete: complete || error != nil, deliver: deliver)
            }
        }

        static let page = musicPage
        static let musicPage = """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>XiPlayer</title></head><body style="font-family:-apple-system,sans-serif;max-width:560px;margin:32px auto;padding:0 16px">
        <h2>Add a music extension</h2>
        <p>Pick the script (.js) file. It is sent to your Apple TV, which asks you to confirm.</p>
        <input id="f" type="file" accept=".js,text/javascript,text/plain"><p><button id="b" style="font-size:18px;padding:10px 20px">Send to Apple TV</button></p>
        <p id="m"></p>
        <script>
        document.getElementById('b').onclick=async function(){
          var m=document.getElementById('m'),f=document.getElementById('f').files[0];
          if(!f){m.textContent='Pick a file first.';return}
          try{var t=await f.text();var r=await fetch(location.pathname,{method:'POST',headers:{'Content-Type':'text/plain'},body:t});
          var s=await r.text();m.textContent=r.ok?'Sent. Confirm on your Apple TV.':(r.status==409?'The TV is already waiting for an answer.':'Failed: '+s)}
          catch(e){m.textContent='Failed: '+e}
        }
        </script></body></html>
        """
    }
}

struct MusicExtensionReceiveScreen: View {
    let model: MusicExtensionsModel
    @State private var receiver = MusicExtensionReceiver()
    @Environment(\.dismiss) private var dismiss
    private enum Field { case accept, discard, close }
    @FocusState private var focus: Field?
    var body: some View {
        VStack(spacing: 28) {
            Text(L10n.text("Add from Phone")).font(.title2.bold())
            Text(L10n.text("On a phone or computer on the same Wi-Fi, open this address and pick the extension file:")).multilineTextAlignment(.center)
            Text(receiver.address ?? L10n.text("Starting…")).font(.system(size: 34, weight: .semibold, design: .monospaced))
                .accessibilityIdentifier("ext.receiver.address")
            if let name = receiver.pendingName {
                Text(L10n.text("Received “%@”. Add it?", name)).font(.headline).accessibilityIdentifier("ext.receiver.pending")
                HStack(spacing: 24) {
                    Button(L10n.text("Add")) { receiver.accept(model); dismiss() }.accessibilityIdentifier("ext.receiver.accept").focused($focus, equals: .accept)
                    Button(L10n.text("Discard")) { receiver.reject() }.accessibilityIdentifier("ext.receiver.reject").focused($focus, equals: .discard)
                }
            }
            if let note = receiver.note { Text(note).foregroundStyle(.secondary) }
            Button(L10n.text("Close")) { dismiss() }.accessibilityIdentifier("ext.receiver.close").focused($focus, equals: .close)
        }
        .padding(60)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.03, green: 0.03, blue: 0.10).ignoresSafeArea())
        .onChange(of: receiver.pendingName) { _, name in focus = name == nil ? .close : .accept }
        .onAppear { focus = .close; receiver.start() }
        .onDisappear { receiver.stop() }
    }
}

/// The same listener for a subscription or live-list address: a phone on the same network opens the address on the
/// TV's code, types or pastes the link (and a name if it wants), and the TV asks before adding it.
@MainActor @Observable final class SubscriptionReceiver {
    private(set) var address: String?
    private(set) var pendingLink: String?
    private struct Manifest: Decodable {
        let id: UUID
        let files: [File]
        struct File: Decodable { let name: String; let size: Int }
    }
    struct PythonRow: Identifiable {
        enum State {
            case waiting, ready(ImportedFiles.StagedPhonePythonFile), failed(String), added
        }
        let id: Int
        let name: String
        let size: Int
        var state: State
    }
    private(set) var pythonRows: [PythonRow] = []
    private(set) var reviewingPython = false
    private(set) var pythonFinished = false
    private var batch: UUID?
    private var staging: URL?
    var canAcceptPython: Bool {
        reviewingPython && !pythonFinished && pythonRows.contains { if case .ready = $0.state { return true }; return false }
    }
    private(set) var pendingName = ""
    private var sessionToken: String?
    private var expiry: Task<Void, Never>?
    private(set) var note: String?
    private var server: MusicExtensionReceiver.Server?

    func start() {
        guard server == nil else { return }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        sessionToken = token
        let made = MusicExtensionReceiver.Server(token: token, page: Self.page, deliverPython: { [weak self] key, url, length in
            await MainActor.run { self?.receivePythonFile(key, url: url, length: length, token: token) ?? "410 Gone" }
        }, pythonBatch: { [weak self] text in
            await MainActor.run { self?.receiveBatch(text, token: token) ?? "410 Gone" }
        }) { [weak self] text in
            await MainActor.run { self?.received(text, token: token) ?? false }
        }
        server = made
        Task {
            do {
                let port = try await made.start()
                guard server === made else { return }
                address = "http://\(MusicExtensionReceiver.localAddress() ?? "127.0.0.1"):\(port)/\(token)"
                expiry = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(900)) } catch { return }
                    guard let self, self.sessionToken == token else { return }
                    self.sessionToken = nil
                    self.server?.stop(); self.server = nil; self.address = nil
                    self.reject()
                    self.note = L10n.text("QR code expired. Reopen this screen to scan again.")
                }
            } catch { if sessionToken == token { note = error.localizedDescription } }
        }
    }

    func stop() {
        sessionToken = nil
        expiry?.cancel(); expiry = nil
        server?.stop(); server = nil; address = nil
        reject(); note = nil
    }

    private func receiveBatch(_ text: String, token: String) -> String {
        guard sessionToken == token else { return "410 Gone" }
        if let id = UUID(uuidString: text), id == batch {
            if !reviewingPython { server?.cancelPython(); finishPythonReview() }
            return "200 OK"
        }
        guard pendingLink == nil, batch == nil else { return "409 Conflict" }
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: Data(text.utf8)),
              (1...ImportedFiles.PhonePythonFile.batchLimit).contains(manifest.files.count) else { return "400 Bad Request" }
        var seen = Set<String>()
        pythonRows = manifest.files.enumerated().map { i, file in
            var state = PythonRow.State.waiting
            if !ImportedFiles.PhonePythonFile.accepts(name: file.name) {
                state = .failed(L10n.text("Choose a valid .py filename."))
            } else if !(1...ImportedFiles.PhonePythonFile.sizeLimit).contains(file.size) {
                state = .failed(L10n.text("File is empty or exceeds 50 MB."))
            } else if !seen.insert(file.name.precomposedStringWithCanonicalMapping.lowercased()).inserted {
                state = .failed(Self.duplicateName)
            }
            let safeName = file.name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
            return PythonRow(id: i, name: String(String(String.UnicodeScalarView(safeName)).prefix(100)),
                             size: file.size, state: state)
        }
        // The full name is needed for writing; the visible row may show a bounded label for an invalid name.
        manifestNames = manifest.files.map(\.name)
        batch = manifest.id
        staging = URL.temporaryDirectory.appending(path: "xi-python-" + UUID().uuidString)
        var allowed: [String: Int] = [:]
        for row in pythonRows {
            if case .waiting = row.state { allowed[manifest.id.uuidString.lowercased() + ":" + String(row.id)] = row.size }
        }
        server?.allowPython(allowed)
        return "200 OK"
    }

    private func finishPythonReview() {
        for i in pythonRows.indices {
            if case .waiting = pythonRows[i].state { pythonRows[i].state = .failed(L10n.text("Upload did not finish.")) }
        }
        reviewingPython = true
    }

    private var manifestNames: [String] = []
    private static var duplicateName: String { L10n.text("A file with this name already exists. Rename it on your phone and try again.") }

    private func receivePythonFile(_ key: String, url: URL, length: Int, token: String) -> String {
        guard sessionToken == token, let batch, let staging, !reviewingPython else { return "410 Gone" }
        let parts = key.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, UUID(uuidString: String(parts[0])) == batch,
              let i = Int(parts[1]), pythonRows.indices.contains(i) else { return "400 Bad Request" }
        guard case .waiting = pythonRows[i].state else { return "409 Conflict" }
        guard length == pythonRows[i].size,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count == length,
              let file = ImportedFiles.PhonePythonFile(name: manifestNames[i], data: data) else {
            pythonRows[i].state = .failed(L10n.text("This is not a compatible UTF-8 Python spider."))
            return "422 Unprocessable Content"
        }
        if ImportedFiles.phonePythonFileExists(file) {
            pythonRows[i].state = .failed(Self.duplicateName)
            return "409 Conflict"
        }
        do {
            pythonRows[i].state = .ready(try ImportedFiles.stagePhonePythonFile(file, in: staging, adopting: url))
            return "200 OK"
        } catch {
            pythonRows[i].state = .failed(L10n.text("Could not save this file."))
            return "500 Internal Server Error"
        }
    }

    func acceptPython(_ store: Store) {
        guard canAcceptPython else { return }
        for i in pythonRows.indices {
            guard case .ready(let file) = pythonRows[i].state else { continue }
            do { try store.importPhonePythonFile(file); pythonRows[i].state = .added }
            catch { pythonRows[i].state = .failed(error.localizedDescription) }
        }
        pythonFinished = true
        clearStaging()
    }

    private func clearStaging() {
        if let staging { try? FileManager.default.removeItem(at: staging) }
        staging = nil
    }

    /// The first line is the link, an optional second line its name. Only a web address is taken.
    private func received(_ text: String, token: String) -> Bool {
        guard sessionToken == token, pendingLink == nil, batch == nil else { return false }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let link = lines.first, !link.isEmpty, link.count < 2000, (try? WebAddress.resolve(typed: link)) != nil else { return false }
        pendingLink = link
        pendingName = lines.count > 1 ? String(lines[1].prefix(80)) : ""
        note = nil
        return true
    }

    func reject() {
        if batch != nil { server?.cancelPython() }
        pendingLink = nil; pendingName = ""; note = nil
        batch = nil; manifestNames = []; pythonRows = []
        reviewingPython = false; pythonFinished = false
        clearStaging()
    }

    static let page = """
    <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    <title>XiPlayer</title></head><body style="font-family:-apple-system,sans-serif;max-width:560px;margin:32px auto;padding:0 16px">
    <h2>Add a subscription</h2>
    <p>Paste a subscription address (TVBox JSON) or a live list (M3U or TXT). It is sent to your Apple TV, which asks you to confirm.</p>
    <p><input id="u" type="url" placeholder="https://" style="width:100%;font-size:18px;padding:10px;box-sizing:border-box"></p>
    <p><input id="n" type="text" placeholder="Name (optional)" style="width:100%;font-size:18px;padding:10px;box-sizing:border-box"></p>
    <p><button id="b" style="font-size:18px;padding:10px 20px">Send to Apple TV</button></p>
    <hr style="margin:24px 0;border:0;border-top:1px solid #aaa">
    <h2>选择 .py 文件 <small style="font-size:0.7em">/ Choose .py files</small></h2>
    <p><label for="py">可多选，最多 \(ImportedFiles.PhonePythonFile.batchLimit) 个，每个最大 \(ImportedFiles.PhonePythonFile.sizeLimit / 1_000_000) MB<br>Choose up to \(ImportedFiles.PhonePythonFile.batchLimit) Python spiders, \(ImportedFiles.PhonePythonFile.sizeLimit / 1_000_000) MB each</label></p>
    <p style="font-size:14px;color:#555">只发送你信任的片源，不要在公共 Wi-Fi 发送含密钥的文件。 / Send only trusted sources. Do not send files with secrets on public Wi-Fi.</p>
    <p><input id="py" type="file" accept=".py" multiple style="max-width:100%;font-size:16px"></p>
    <p><button id="sendpy" type="button" style="font-size:18px;padding:10px 20px">发送文件 / Send files</button></p>
    <p id="m" role="status" aria-live="polite"></p>
    <ul id="fileResults" style="overflow-wrap:anywhere"></ul>
    <script>
    document.getElementById('sendpy').onclick=async function(){
      var m=document.getElementById('m'),list=document.getElementById('fileResults'),files=Array.from(document.getElementById('py').files),b=this;
      if(!files.length||files.length>\(ImportedFiles.PhonePythonFile.batchLimit)){m.textContent='请选择 1 至 \(ImportedFiles.PhonePythonFile.batchLimit) 个 .py 文件 / Select 1 to \(ImportedFiles.PhonePythonFile.batchLimit) .py files.';return}
      b.disabled=true;list.replaceChildren();
      var bytes=crypto.getRandomValues(new Uint8Array(16));
      var h=Array.from(bytes,x=>x.toString(16).padStart(2,'0')).join('');
      var id=h.slice(0,8)+'-'+h.slice(8,12)+'-'+h.slice(12,16)+'-'+h.slice(16,20)+'-'+h.slice(20);
      var batch=location.pathname+'/py-batch';
      try{
        var r=await fetch(batch,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({id:id,files:files.map(f=>({name:f.name,size:f.size}))})});
        if(!r.ok){m.textContent='电视未接收这批文件，请先处理电视上的项目 / Batch not accepted. Check Apple TV first.';return}
        for(var i=0;i<files.length;i++){
          var f=files[i],row=document.createElement('li'),msg;
          list.append(row);row.textContent=f.name+' · 正在发送 / Sending';
          if(!f.name.toLowerCase().endsWith('.py'))msg='请选择有效的 .py 文件 / Invalid .py filename';
          else if(!f.size||f.size>\(ImportedFiles.PhonePythonFile.sizeLimit))msg='文件为空或超过 50 MB / Empty or over 50 MB';
          else try{
            var a=await fetch(location.pathname+'/py',{method:'POST',headers:{'Content-Type':'application/octet-stream','X-XiPlayer-File':id+':'+i},body:f});
            msg=a.ok?'已送达，待确认 / Sent, awaiting confirmation':a.status===409?'未接收：请查看电视上的说明 / Not accepted: see Apple TV':a.status===422?'文件不兼容 / Incompatible file':'未发送 / Not sent';
          }catch(e){msg='传输中断 / Transfer interrupted'}
          row.textContent=f.name+' · '+msg;
        }
        var end=await fetch(batch,{method:'POST',headers:{'Content-Type':'text/plain'},body:id});
        m.textContent=end.ok?'请在电视查看结果并确认添加 / Review and confirm on Apple TV.':'未完成，请在电视取消后重试 / Not finished. Cancel on Apple TV and try again.';
      }catch(e){m.textContent='发送失败，请在电视取消后重试 / Could not send. Cancel on Apple TV and try again.'}
      finally{b.disabled=false}
    };
    document.getElementById('b').onclick=async function(){
      var m=document.getElementById('m'),u=document.getElementById('u').value.trim(),n=document.getElementById('n').value.trim();
      if(!u){m.textContent='Paste an address first.';return}
      try{var r=await fetch(location.pathname,{method:'POST',headers:{'Content-Type':'text/plain'},body:u+'\\n'+n});
      m.textContent=r.ok?'Sent. Confirm on your Apple TV.':(r.status==409?'The TV is waiting for an answer, or this is not a web address.':'Failed')}
      catch(e){m.textContent='Failed: '+e}
    }
    </script></body></html>
    """
}

struct SubscriptionReceiveScreen: View {
    @Environment(Store.self) private var store
    @State private var receiver = SubscriptionReceiver()
    @Environment(\.dismiss) private var dismiss
    private enum Field { case accept, discard, close }
    @FocusState private var focus: Field?
    var body: some View {
        VStack(spacing: 24) {
            Text(L10n.text("Add from Phone")).font(.title2.bold())
            Text(L10n.text("Scan the code on the same Wi-Fi to paste an address or send a .py file.")).multilineTextAlignment(.center)
            if !receiver.pythonRows.isEmpty { pythonReview }
            else if let address = receiver.address {
                if let image = QRCode.image(address, scale: 8) {
                    Image(image, scale: 1, label: Text(L10n.text("Address code"))).interpolation(.none).resizable().scaledToFit()
                        .frame(width: 320, height: 320).background(.white)
                }
                Text(address).font(.system(size: 28, weight: .semibold, design: .monospaced)).accessibilityIdentifier("sub.receiver.address")
            } else {
                if receiver.note == nil { Text(L10n.text("Starting…")).font(.title3) }
            }
            if let link = receiver.pendingLink {
                Text(L10n.text("Received %@. Add it?", receiver.pendingName.isEmpty ? link : receiver.pendingName + " · " + link))
                    .font(.headline).lineLimit(3).accessibilityIdentifier("sub.receiver.pending")
                HStack(spacing: 24) {
                    Button(L10n.text("Add")) {
                        let link = link, name = receiver.pendingName
                        receiver.reject()
                        Task { await store.importSubscription(address: link, name: name) }
                        dismiss()
                    }
                    .focused($focus, equals: .accept)
                    Button(L10n.text("Discard")) { receiver.reject() }.focused($focus, equals: .discard)
                }
            }
            if let note = receiver.note { Text(note).foregroundStyle(.secondary) }
            Button(L10n.text("Close")) { dismiss() }.focused($focus, equals: .close)
        }
        .padding(50)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.03, green: 0.03, blue: 0.10).ignoresSafeArea())
        .onChange(of: receiver.pendingLink != nil || receiver.canAcceptPython) { _, pending in focus = pending ? .accept : .close }
        .onAppear { focus = .close; receiver.start() }
        .onDisappear { receiver.stop() }
    }
    private var pythonReview: some View {
        VStack(alignment: .leading, spacing: 16) {
            List(receiver.pythonRows) { row in
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.name.isEmpty ? L10n.text("Invalid filename") : row.name).lineLimit(2)
                    switch row.state {
                    case .waiting: Text(L10n.text("Waiting for file…")).foregroundStyle(.secondary)
                    case .ready: Label(L10n.text("Ready to add"), systemImage: "checkmark.circle")
                    case .failed(let message): Label(message, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                    case .added: Label(L10n.text("Added"), systemImage: "checkmark.circle.fill")
                    }
                }
                .focusable()
            }
            .frame(maxHeight: 430)
            .accessibilityIdentifier("sub.receiver.python.results")
            HStack(spacing: 24) {
                if receiver.canAcceptPython {
                    Button(L10n.text("Add valid files")) { receiver.acceptPython(store) }
                        .focused($focus, equals: .accept).accessibilityIdentifier("sub.receiver.python.accept")
                }
                if !receiver.pythonFinished {
                    Button(L10n.text("Discard")) { receiver.reject() }.focused($focus, equals: .discard)
                }
            }
        }
    }
}

/// The export listener (#T592, locked down in #T602): the TV serves one page whose button downloads the
/// already-encrypted backup file once, then the listener closes.
@MainActor @Observable final class BackupExportServer {
    private(set) var address: String?
    private(set) var note: String?
    /// True after the one download went out and the listener closed.
    private(set) var sent = false
    private var server: MusicExtensionReceiver.Server?

    func start(backup: Data, name: String) {
        guard server == nil else { return }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let made = MusicExtensionReceiver.Server(token: token, page: Self.page, download: (name, backup)) { _ in false }
        made.onDownloaded = { [weak self] in Task { @MainActor in self?.sent = true; self?.stop() } }
        server = made
        Task {
            do {
                let port = try await made.start()
                guard server === made else { return }
                address = "http://\(MusicExtensionReceiver.localAddress() ?? "127.0.0.1"):\(port)/\(token)"
            } catch { note = error.localizedDescription }
        }
    }

    func stop() { server?.stop(); server = nil; address = nil }

    static let page = """
    <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    <title>XiPlayer</title></head><body style="font-family:-apple-system,sans-serif;max-width:560px;margin:32px auto;padding:0 16px">
    <h2>XiPlayer backup</h2>
    <p>Download the backup file from your Apple TV. It is encrypted with the backup password set on the TV; you need it to restore.</p>
    <p><a id="d" style="font-size:18px"><button style="font-size:18px;padding:10px 20px">Download Backup</button></a></p>
    <script>document.getElementById('d').href = location.pathname + '/dl';</script>
    </body></html>
    """
}

/// The restore listener (#T592, locked down in #T602): a phone picks the backup file on the TV's page and sends
/// it; the TV asks before merging it in. A locked file waits for its password first; the listener closes the
/// moment a restore succeeds.
@MainActor @Observable final class BackupRestoreServer {
    private(set) var address: String?
    private(set) var pending: SubscriptionBackup?
    /// A locked file that arrived whole, waiting for its password.
    private(set) var locked: String?
    private(set) var note: String?
    private var server: MusicExtensionReceiver.Server?

    func start() {
        guard server == nil else { return }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let made = MusicExtensionReceiver.Server(token: token, page: Self.page) { [weak self] text in
            await MainActor.run { self?.received(text) ?? false }
        }
        server = made
        Task {
            do {
                let port = try await made.start()
                guard server === made else { return }
                address = "http://\(MusicExtensionReceiver.localAddress() ?? "127.0.0.1"):\(port)/\(token)"
            } catch { note = error.localizedDescription }
        }
    }

    func stop() { server?.stop(); server = nil; address = nil; pending = nil; locked = nil }

    private func received(_ text: String) -> Bool {
        guard pending == nil, locked == nil else { return false }
        if let backup = SubscriptionBackup.decode(text) { pending = backup; note = nil; return true }
        if BackupProtection.isProtected(text) { locked = text; note = nil; return true }
        note = L10n.text("This file is not a XiPlayer backup.")
        return false
    }

    func reject() { pending = nil; locked = nil }

    /// Tries the password on the waiting locked file. True when it opened and became the pending restore.
    func unlock(_ password: String) -> Bool {
        guard let text = locked, let backup = BackupProtection.decrypt(text, password: password) else { return false }
        locked = nil
        pending = backup
        return true
    }

    static let page = """
    <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    <title>XiPlayer</title></head><body style="font-family:-apple-system,sans-serif;max-width:560px;margin:32px auto;padding:0 16px">
    <h2>Restore a backup</h2>
    <p>Pick the XiPlayer backup file. It is sent to your Apple TV, which asks you to confirm before merging it in.</p>
    <input id="f" type="file" accept=".json,application/json"><p><button id="b" style="font-size:18px;padding:10px 20px">Send to Apple TV</button></p>
    <p id="m"></p>
    <script>
    document.getElementById('b').onclick=async function(){
      var m=document.getElementById('m'),f=document.getElementById('f').files[0];
      if(!f){m.textContent='Pick a file first.';return}
      try{var t=await f.text();var r=await fetch(location.pathname,{method:'POST',headers:{'Content-Type':'text/plain'},body:t});
      var s=await r.text();m.textContent=r.ok?'Sent. Confirm on your Apple TV.':(r.status==409?'Not a XiPlayer backup, or the TV is waiting for an answer.':'Failed: '+s)}
      catch(e){m.textContent='Failed: '+e}
    }
    </script></body></html>
    """
}

/// What a restore asks before merging, on either platform: how many subscriptions are new, and which sign-ins come along.
@MainActor
func backupRestorePrompt(_ backup: SubscriptionBackup, store: Store) -> String {
    let added = backup.addedSubscriptions(current: store.subscriptions)
    var parts = [added == 1 ? L10n.text("1 new subscription.") : L10n.text("%lld new subscriptions.", added)]
    let signIns = backup.signInSummary
    var kinds: [String] = []
    if signIns.drives { kinds.append(L10n.text("drive accounts")) }
    if signIns.servers > 0 { kinds.append(L10n.text("%lld server(s)", signIns.servers)) }
    if signIns.bilibili { kinds.append("Bilibili") }
    if signIns.douyin { kinds.append(L10n.text("Douyin")) }
    if !kinds.isEmpty { parts.append(L10n.text("Sign-ins (%@) in the file replace the saved ones.", kinds.joined(separator: ", "))) }
    if let music = backup.music?.portable(), !music.isEmpty {
        var details: [String] = []
        let liked = music.likedSongs.count + music.likedCollections.count + music.likedArtists.count
        if liked > 0 { details.append(L10n.text("%lld liked music item(s)", liked)) }
        if !music.playlists.isEmpty { details.append(L10n.text("%lld playlist(s)", music.playlists.count)) }
        let sources = music.lxSources.count + music.extensions.count
        if sources > 0 { details.append(L10n.text("%lld music source(s)/extension(s), restored off", sources)) }
        let incomplete = music.lxSources.filter { $0.origin == nil }.count + music.extensions.filter { $0.origin == nil }.count
        if incomplete > 0 { details.append(L10n.text("%lld without an address to re-add", incomplete)) }
        if let omitted = music.omittedMusicItems { details.append(L10n.text("%lld music item(s) skipped", omitted)) }
        parts.append(L10n.text("Music in the file: %@. It merges; nothing is removed.", details.joined(separator: ", ")))
    }
    return parts.joined(separator: " ")
}

/// 备份与恢复 (#T592): export and restore over the local network, the Apple TV having no Files picker.
struct TVBackupPage: View {
    @Environment(Store.self) private var store
    @State private var exporting = false
    @State private var restoring = false
    var body: some View {
        TVSettingsSubpage(symbol: "externaldrive.fill", title: L10n.text("Back Up or Restore")) {
            TVSettingsSection(footer: L10n.text("One file with every subscription and the saved sign-ins (drive cookies, servers, Bilibili and Douyin). The file holds sign-in information: keep it safe.")) {
                TVSettingsAction(title: L10n.text("Export Backup")) { exporting = true }
                    .accessibilityIdentifier("backup.export")
                TVSettingsAction(title: L10n.text("Restore from Backup")) { restoring = true }
                    .accessibilityIdentifier("backup.restore")
            }
        }
        .fullScreenCover(isPresented: $exporting) { TVBackupExportScreen().environment(store) }
        .fullScreenCover(isPresented: $restoring) { TVBackupRestoreScreen().environment(store) }
    }
}

private struct TVBackupExportScreen: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var server = BackupExportServer()
    // #T602: the backup is encrypted with this password before the listener even starts.
    @State private var password = ""
    @State private var passwordCheck = ""
    @State private var failed: String?
    var body: some View {
        VStack(spacing: 24) {
            Text(L10n.text("Export Backup")).font(.title2.bold())
            if server.address == nil, !server.sent {
                Text(L10n.text("Set a backup password. The whole backup file is encrypted with it before it leaves the Apple TV; you need it to restore."))
                    .multilineTextAlignment(.center)
                SecureField(L10n.text("Password (6+ characters)"), text: $password).frame(width: 520)
                SecureField(L10n.text("Confirm password"), text: $passwordCheck).frame(width: 520)
                if let failed { Text(failed).foregroundStyle(.secondary) }
                Button(L10n.text("Encrypt and Continue")) { start() }.accessibilityIdentifier("backup.export.start")
            } else {
                Text(L10n.text("Scan the code with a phone or computer on the same Wi-Fi, then tap Download Backup on the page. The file is encrypted with your backup password."))
                    .multilineTextAlignment(.center)
                if let address = server.address {
                    if let image = QRCode.image(address, scale: 8) {
                        Image(image, scale: 1, label: Text(L10n.text("Address code"))).interpolation(.none).resizable().scaledToFit()
                            .frame(width: 320, height: 320).background(.white)
                    }
                    Text(address).font(.system(size: 28, weight: .semibold, design: .monospaced)).accessibilityIdentifier("backup.export.address")
                } else if server.sent {
                    Text(L10n.text("Downloaded. The listener is closed.")).font(.title3)
                } else {
                    Text(L10n.text("Starting…")).font(.title3)
                }
                if let note = server.note { Text(note).foregroundStyle(.secondary) }
            }
            Button(L10n.text("Close")) { dismiss() }
        }
        .padding(50)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.03, green: 0.03, blue: 0.10).ignoresSafeArea())
        .onDisappear { server.stop() }
    }

    private func start() {
        guard BackupProtection.acceptable(password) else { failed = L10n.text("The password needs at least 6 characters."); return }
        guard password == passwordCheck else { failed = L10n.text("Passwords don't match."); return }
        failed = nil
        let chosen = password
        password = ""; passwordCheck = ""
        do {
            let data = try BackupProtection.encrypt(store.makeSubscriptionBackup(), password: chosen)
            server.start(backup: data, name: SubscriptionBackup.fileName())
        } catch {
            failed = L10n.text("Couldn't write the backup: %@", error.localizedDescription)
        }
    }
}

private struct TVBackupRestoreScreen: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var server = BackupRestoreServer()
    @State private var restored: String?
    @State private var unlock = ""
    @State private var unlockNote: String?
    private enum Field { case accept, discard, close }
    @FocusState private var focus: Field?
    var body: some View {
        VStack(spacing: 24) {
            Text(L10n.text("Restore from Backup")).font(.title2.bold())
            Text(L10n.text("Scan the code with a phone or computer on the same Wi-Fi, then pick the backup file on the page.")).multilineTextAlignment(.center)
            if let address = server.address {
                if let image = QRCode.image(address, scale: 8) {
                    Image(image, scale: 1, label: Text(L10n.text("Address code"))).interpolation(.none).resizable().scaledToFit()
                        .frame(width: 320, height: 320).background(.white)
                }
                Text(address).font(.system(size: 28, weight: .semibold, design: .monospaced)).accessibilityIdentifier("backup.restore.address")
            } else if restored == nil {
                Text(L10n.text("Starting…")).font(.title3)
            }
            if server.locked != nil {
                Text(L10n.text("This backup is locked. Enter the password it was exported with.")).multilineTextAlignment(.center)
                SecureField(L10n.text("Password"), text: $unlock).frame(width: 520)
                Button(L10n.text("Unlock")) {
                    unlockNote = server.unlock(unlock) ? nil : L10n.text("Wrong password or damaged file.")
                    unlock = ""
                }
                .accessibilityIdentifier("backup.restore.unlock")
                if let unlockNote { Text(unlockNote).foregroundStyle(.secondary) }
            }
            if let backup = server.pending {
                Text(backupRestorePrompt(backup, store: store)).font(.headline).multilineTextAlignment(.center).accessibilityIdentifier("backup.restore.pending")
                HStack(spacing: 24) {
                    Button(L10n.text("Restore")) {
                        // The merge succeeded: the listener has done its job and closes right away (#T602).
                        restored = store.restoreSubscriptionBackup(backup)
                        server.stop()
                    }
                    .accessibilityIdentifier("backup.restore.accept").focused($focus, equals: .accept)
                    Button(L10n.text("Discard")) { server.reject() }.focused($focus, equals: .discard)
                }
            }
            if let restored { Text(restored).foregroundStyle(.secondary) }
            if let note = server.note { Text(note).foregroundStyle(.secondary) }
            Button(L10n.text("Close")) { dismiss() }.focused($focus, equals: .close)
        }
        .padding(50)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.03, green: 0.03, blue: 0.10).ignoresSafeArea())
        .onChange(of: server.pending == nil) { _, gone in focus = gone ? .close : .accept }
        .onAppear { focus = .close; server.start() }
        .onDisappear { server.stop() }
    }
}
#endif
