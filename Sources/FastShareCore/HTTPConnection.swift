import Foundation
import Network

/// URL layout of a share link: `/<token>` is the landing page, `/<token>/download` and
/// `/<token>/view` stream the file. A separate receive token serves `/<token>/upload`.
enum ShareRoute: Equatable {
    enum Disposition: String {
        case attachment
        case inline
    }

    case home
    case landing(token: String)
    case file(token: String, Disposition)
    case upload(token: String)
    case notFound

    init(path: String) {
        let parts = path.split(separator: "/")
        guard let first = parts.first else {
            self = .home
            return
        }
        guard ShareToken.isWellFormed(first) else {
            self = .notFound
            return
        }
        let token = String(first)
        switch parts.count {
        case 1: self = .landing(token: token)
        case 2 where parts[1] == "download": self = .file(token: token, .attachment)
        case 2 where parts[1] == "view": self = .file(token: token, .inline)
        case 2 where parts[1] == "upload": self = .upload(token: token)
        default: self = .notFound
        }
    }
}

/// An open shared file plus the metadata a response needs.
struct OpenedFile {
    let handle: FileHandle
    let name: String
    let size: UInt64
    let etag: String
    let mimeType: String

    /// Nil when the path no longer leads to a readable regular file.
    init?(url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        self.handle = handle
        name = url.lastPathComponent.precomposedStringWithCanonicalMapping
        size = UInt64(info.st_size)
        let modified = info.st_mtimespec
        etag = "\"\(String(size, radix: 16))-\(String(modified.tv_sec, radix: 16)).\(String(modified.tv_nsec, radix: 16))\""
        mimeType = MIMEType.forFileName(name)
    }
}

/// Serves requests on one TCP connection, keep-alive included. All state is confined to `queue`.
final class HTTPConnection: @unchecked Sendable {
    private static let chunkSize = 1 << 20
    private static let idleTimeout: TimeInterval = 30
    private static let saveError = "Couldn’t save to Downloads. Check permissions and free space on the Mac."

    private let connection: NWConnection
    private let context: HTTPServer.Context
    private let onClose: @Sendable (ObjectIdentifier) -> Void
    /// The device on the other end: its address without the port, so all of a phone's connections
    /// count as one device.
    private let client: String
    private let queue = DispatchQueue(label: "app.fastshare.connection")

    private var buffer: [UInt8] = []
    private var peerClosed = false
    private var closed = false
    private var idleTimer: DispatchSourceTimer?
    private var transfer: Transfer?
    private var upload: IncomingFile?

    private struct Transfer {
        let id: TransferTracker.TransferID
        let file: FileHandle
        let keepAlive: Bool
        var offset: UInt64
        var remaining: UInt64
    }

    private enum Lookup {
        case found(OpenedFile)
        case unavailable(HTTPStatus, page: String)
    }

    init(_ connection: NWConnection, context: HTTPServer.Context, onClose: @escaping @Sendable (ObjectIdentifier) -> Void) {
        self.connection = connection
        self.context = context
        self.onClose = onClose
        if case .hostPort(let host, _) = connection.endpoint {
            client = host.debugDescription
        } else {
            client = connection.endpoint.debugDescription
        }
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        connection.start(queue: queue)
        queue.async { self.readNextRequest() }
    }

    func cancel() {
        queue.async { self.close() }
    }

    // MARK: - Requests

    private func readNextRequest() {
        guard !closed else { return }
        switch HTTPRequestParser.parse(buffer) {
        case .complete(let request, let consumed):
            buffer.removeFirst(consumed)
            idleTimer?.cancel()
            idleTimer = nil
            respond(to: request)
        case .malformed:
            sendPage(.badRequest, SharePages.badRequest(), isHead: false, keepAlive: false)
        case .headTooLarge:
            sendPage(.requestHeaderFieldsTooLarge, SharePages.badRequest(), isHead: false, keepAlive: false)
        case .incomplete:
            if peerClosed {
                close()
                return
            }
            if idleTimer == nil { armIdleTimer() }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
                guard let self else { return }
                if let data { self.buffer.append(contentsOf: data) }
                if isComplete { self.peerClosed = true }
                if error != nil {
                    self.close()
                } else {
                    self.readNextRequest()
                }
            }
        }
    }

    /// Limit header time and idle time between upload chunks, not total transfer time.
    private func armIdleTimer() {
        if idleTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in self?.close() }
            timer.activate()
            idleTimer = timer
        }
        idleTimer?.schedule(deadline: .now() + Self.idleTimeout)
    }

    private func respond(to request: HTTPRequestHead) {
        let keepAlive = request.wantsKeepAlive && !request.hasBody && !peerClosed
        let isHead = request.method == "HEAD"
        let route = ShareRoute(path: request.path)
        let isUpload = if case .upload = route { true } else { false }
        guard isHead || request.method == "GET" || (isUpload && request.method == "POST") else {
            sendPage(.methodNotAllowed, SharePages.methodNotAllowed(), isHead: false, keepAlive: false,
                     extraHeaders: [("Allow", isUpload ? "GET, HEAD, POST" : "GET, HEAD")])
            return
        }

        switch route {
        case .home:
            sendPage(.ok, SharePages.home(senderName: context.senderName), isHead: isHead, keepAlive: keepAlive)
        case .notFound:
            sendPage(.notFound, SharePages.pageNotFound(), isHead: isHead, keepAlive: keepAlive)
        case .upload(let token):
            guard let link = context.registry.uploadLink, link.id == token else {
                sendPage(.notFound, SharePages.linkNotFound(), isHead: isHead, keepAlive: false)
                return
            }
            if request.method == "POST" {
                beginUpload(request, link: link)
            } else {
                sendPage(.ok, SharePages.upload(senderName: context.senderName), isHead: isHead, keepAlive: keepAlive)
            }
        case .landing(let token):
            switch lookUp(token) {
            case .found(let file):
                let page = SharePages.landing(fileName: file.name, size: file.size, mimeType: file.mimeType,
                                              token: token, senderName: context.senderName)
                sendPage(.ok, page, isHead: isHead, keepAlive: keepAlive)
            case .unavailable(let status, let page):
                sendPage(status, page, isHead: isHead, keepAlive: keepAlive)
            }
        case .file(let token, let disposition):
            switch lookUp(token) {
            case .found(let file):
                sendFile(file, token: token, disposition: disposition, request: request, keepAlive: keepAlive)
            case .unavailable(let status, let page):
                sendPage(status, page, isHead: isHead, keepAlive: keepAlive)
            }
        }
    }

    private func lookUp(_ token: String) -> Lookup {
        guard let shared = context.registry.file(for: token) else {
            return .unavailable(.notFound, page: SharePages.linkNotFound())
        }
        guard shared.isActive else {
            return .unavailable(.forbidden, page: SharePages.linkInactive(token: token))
        }
        guard let file = OpenedFile(url: shared.fileURL) else {
            return .unavailable(.gone, page: SharePages.fileUnavailable())
        }
        return .found(file)
    }

    // MARK: - Uploads

    /// One raw File per POST. The browser supplies its byte length and a percent-encoded name.
    private func beginUpload(_ request: HTTPRequestHead, link: UploadLink) {
        guard request.header("transfer-encoding") == nil,
              let length = request.header("content-length"), length.utf8.allSatisfy({ (48...57).contains($0) }),
              let size = Int(length), size >= buffer.count,
              let name = IncomingFile.fileName(from: request.header("x-file-name")) else {
            sendPage(.badRequest, SharePages.badRequest(), isHead: false, keepAlive: false)
            return
        }
        do {
            upload = try IncomingFile(link: link, name: name, size: size)
        } catch {
            finishUpload(.internalServerError, Self.saveError)
            return
        }
        if request.header("expect")?.lowercased() == "100-continue" {
            connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .idempotent)
        }
        // The receive that completed the header may already contain some or all of the body.
        receiveUploadChunk(buffer, remaining: size)
        buffer.removeAll()
    }

    private func receiveUploadChunk(_ data: some DataProtocol, remaining: Int) {
        guard let upload else { return }
        guard context.registry.uploadLink?.id == upload.link.id else {
            finishUpload(.notFound, "This link has closed.")
            return
        }
        let left = remaining - data.count
        do {
            try upload.file.write(contentsOf: data)
            if left == 0 {
                let name = try upload.finish()
                context.transfers.uploaded(token: upload.link.id, fileName: name)
                finishUpload(.created, name)
                return
            }
        } catch {
            finishUpload(.internalServerError, Self.saveError)
            return
        }

        guard !peerClosed else { close(); return }
        armIdleTimer()
        connection.receive(minimumIncompleteLength: 1, maximumLength: min(Self.chunkSize, left)) {
            [weak self] data, _, isComplete, error in
            guard let self else { return }
            guard error == nil, let data else { self.close(); return }
            self.peerClosed = isComplete
            self.receiveUploadChunk(data, remaining: left)
        }
    }

    private func finishUpload(_ status: HTTPStatus, _ message: String) {
        idleTimer?.cancel()
        upload = nil
        sendPage(status, message, isHead: false, keepAlive: false, contentType: "text/plain")
    }

    // MARK: - Responses

    private func sendFile(_ file: OpenedFile, token: String, disposition: ShareRoute.Disposition,
                          request: HTTPRequestHead, keepAlive: Bool) {
        var rangeHeader = request.header("range")
        if let ifRange = request.header("if-range"), ifRange != file.etag {
            rangeHeader = nil // The client's copy is stale: send the whole file.
        }

        var headers = baseHeaders(keepAlive: keepAlive) + [
            ("Content-Type", file.mimeType),
            ("Content-Disposition", ContentDisposition.header(disposition.rawValue, fileName: file.name)),
            ("Accept-Ranges", "bytes"),
            ("ETag", file.etag),
            ("Cache-Control", "no-store"),
            ("X-Content-Type-Options", "nosniff"),
        ]
        let status: HTTPStatus
        let start: UInt64
        let length: UInt64
        switch ByteRange.select(header: rangeHeader, fileSize: file.size) {
        case .entire:
            status = .ok
            start = 0
            length = file.size
        case .partial(let range):
            status = .partialContent
            start = range.lowerBound
            length = range.upperBound - range.lowerBound + 1
            headers.append(("Content-Range", "bytes \(range.lowerBound)-\(range.upperBound)/\(file.size)"))
        case .unsatisfiable:
            let headers = baseHeaders(keepAlive: keepAlive) + [
                ("Content-Range", "bytes */\(file.size)"),
                ("Content-Length", "0"),
            ]
            send(HTTPResponseHead(status: .rangeNotSatisfiable, headers: headers).serialized(), keepAlive: keepAlive)
            return
        }
        headers.append(("Content-Length", String(length)))
        let head = HTTPResponseHead(status: status, headers: headers).serialized()

        guard request.method == "GET" else {
            send(head, keepAlive: keepAlive)
            return
        }
        do {
            try file.handle.seek(toOffset: start)
        } catch {
            close()
            return
        }
        let id = context.transfers.begin(token: token, client: client, fileVersion: file.etag, fileSize: file.size)
        transfer = Transfer(id: id, file: file.handle, keepAlive: keepAlive, offset: start, remaining: length)
        connection.send(content: head, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if error != nil {
                self.close()
            } else {
                self.sendNextChunk()
            }
        })
    }

    /// Streams the body one chunk at a time, reading the next chunk only after the previous one
    /// was handed to the network, so memory stays flat for files of any size.
    private func sendNextChunk() {
        guard !closed, var transfer else { return }
        if transfer.remaining == 0 {
            self.transfer = nil
            context.transfers.end(transfer.id)
            finishResponse(keepAlive: transfer.keepAlive)
            return
        }
        let chunk: Data
        do {
            chunk = try transfer.file.read(upToCount: Int(min(UInt64(Self.chunkSize), transfer.remaining))) ?? Data()
        } catch {
            close()
            return
        }
        guard !chunk.isEmpty else {
            close() // The file shrank mid-transfer; the promised Content-Length can't be met.
            return
        }
        let sent = transfer.offset..<transfer.offset + UInt64(chunk.count)
        transfer.offset = sent.upperBound
        transfer.remaining -= UInt64(chunk.count)
        self.transfer = transfer
        context.transfers.sent(sent, by: transfer.id)
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if error != nil {
                self.close()
            } else {
                self.sendNextChunk()
            }
        })
    }

    private func sendPage(_ status: HTTPStatus, _ text: String, isHead: Bool, keepAlive: Bool,
                          extraHeaders: [(String, String)] = [], contentType: String = "text/html") {
        let body = Data(text.utf8)
        let headers = baseHeaders(keepAlive: keepAlive) + [
            ("Content-Type", "\(contentType); charset=utf-8"),
            ("Content-Length", String(body.count)),
            ("Cache-Control", "no-store"),
        ] + extraHeaders
        var data = HTTPResponseHead(status: status, headers: headers).serialized()
        if !isHead { data.append(body) }
        send(data, keepAlive: keepAlive)
    }

    private func send(_ data: Data, keepAlive: Bool) {
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if error != nil {
                self.close()
            } else {
                self.finishResponse(keepAlive: keepAlive)
            }
        })
    }

    private func baseHeaders(keepAlive: Bool) -> [(String, String)] {
        [
            ("Date", HTTPDate.now()),
            ("Server", "FastShare"),
            ("Connection", keepAlive ? "keep-alive" : "close"),
        ]
    }

    private func finishResponse(keepAlive: Bool) {
        if keepAlive {
            readNextRequest()
        } else {
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { [weak self] _ in self?.close() })
        }
    }

    private func close() {
        guard !closed else { return }
        closed = true
        upload = nil
        idleTimer?.cancel()
        idleTimer = nil
        if let transfer {
            self.transfer = nil
            context.transfers.end(transfer.id)
        }
        connection.stateUpdateHandler = nil
        connection.cancel()
        onClose(ObjectIdentifier(self))
    }
}
