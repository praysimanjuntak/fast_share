import Foundation
import os

/// A file the server may serve, addressed by its link token.
public struct ServedFile: Sendable, Equatable {
    public var token: String
    public var fileURL: URL
    public var isActive: Bool

    public init(token: String, fileURL: URL, isActive: Bool) {
        self.token = token
        self.fileURL = fileURL
        self.isActive = isActive
    }
}

/// A fresh, write-only link for the lifetime of the Mac's receive sheet.
public struct UploadLink: Identifiable, Sendable {
    public let id = ShareToken.generate()
    public var path: String { "\(id)/upload" }
    let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }
}

/// Thread-safe token → file table: the app writes it, connection queues read it per request,
/// so toggling a link takes effect on the very next request.
public final class ShareRegistry: Sendable {
    private let files = OSAllocatedUnfairLock<[String: ServedFile]>(initialState: [:])
    private let upload = OSAllocatedUnfairLock<UploadLink?>(initialState: nil)

    public init() {}

    public var uploadLink: UploadLink? {
        get { upload.withLock { $0 } }
        set { upload.withLock { $0 = newValue } }
    }

    public func replaceAll(with newFiles: [ServedFile]) {
        let table = Dictionary(newFiles.map { ($0.token, $0) }, uniquingKeysWith: { _, last in last })
        files.withLock { $0 = table }
    }

    public func file(for token: String) -> ServedFile? {
        files.withLock { $0[token] }
    }
}
