import Foundation

/// Best-effort durable copy for signatures that do not grant a shared App Group.
/// The app can only mirror lines received while its control connection is alive.
enum AppLogArchive {
    static var fileURL: URL? {
        guard let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root.appendingPathComponent("tunnel-received.log")
    }

    static var fileSize: UInt64 {
        guard let path = fileURL?.path,
              let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return 0 }
        return (attrs[.size] as? NSNumber)?.uint64Value ?? 0
    }

    static var fileModifiedAt: Date? {
        guard let path = fileURL?.path,
              let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        return attrs[.modificationDate] as? Date
    }

    static func append(_ text: String) {
        guard let url = fileURL, let data = text.data(using: .utf8), !data.isEmpty else { return }
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(
                atPath: url.path, contents: nil,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        handle.seekToEndOfFile()
        handle.write(data)
        try? handle.close()
    }

    static func readTail(maxBytes: UInt64 = 200_000) -> String {
        guard let url = fileURL, let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let end = handle.seekToEndOfFile()
        handle.seek(toFileOffset: end > maxBytes ? end - maxBytes : 0)
        let data = handle.readData(ofLength: Int(min(end, maxBytes)))
        let text = String(decoding: data, as: UTF8.self)
        if end > maxBytes, let newline = text.firstIndex(of: "\n") {
            return String(text[text.index(after: newline)...])
        }
        return text
    }

    static func clear() {
        guard let url = fileURL else { return }
        try? Data().write(to: url)
    }
}
