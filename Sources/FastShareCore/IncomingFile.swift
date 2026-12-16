import Darwin
import Foundation

/// One upload, staged on the destination volume until every byte arrives.
final class IncomingFile {
    let link: UploadLink
    let file: FileHandle
    private let name: String
    private let temporary: URL

    static func fileName(from header: String?) -> String? {
        guard let name = header?.removingPercentEncoding?.trimmingCharacters(in: .whitespaces),
              !name.isEmpty, !name.utf8.starts(with: ".".utf8), name.utf8.count <= 255,
              name.rangeOfCharacter(from: .controlCharacters) == nil,
              name.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:")) == nil else { return nil }
        return name
    }

    init(link: UploadLink, name: String, size: Int) throws {
        self.link = link
        self.name = name
        let manager = FileManager.default
        try manager.createDirectory(at: link.directory, withIntermediateDirectories: true)
        let volume = try link.directory.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        if let available = volume.volumeAvailableCapacity, size > available {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        let staging = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                      appropriateFor: link.directory, create: true)
        temporary = staging.appending(component: "upload")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            let error = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            try? manager.removeItem(at: staging)
            throw error
        }
        file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: temporary.deletingLastPathComponent())
    }

    /// The exclusive rename also handles two phones finishing the same name simultaneously.
    func finish() throws -> String {
        try file.close()
        var candidate = name
        var number = 2
        while true {
            let destination = link.directory.appending(component: candidate, directoryHint: .notDirectory)
            if renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return candidate }
            guard errno == EEXIST else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            let stem = (name as NSString).deletingPathExtension
            candidate = "\(stem) (\(number))\(name.dropFirst(stem.count))"
            number += 1
        }
    }
}
