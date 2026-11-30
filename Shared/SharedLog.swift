import Foundation

/// Append-only log file in the shared App Group container, since the
/// extension is a separate process from the main app and Mobile's own
/// DumpLogs() ring buffer lives in whichever process calls it.
enum SharedLog {
    /// App Group actually granted by the provisioning profile embedded by the signer, so it
    /// survives re-signing under any bundle id. Falls back to "group.<bundle id>".
    static var groupID: String { groupOverride ?? defaultGroupID }

    /// Set once by the extension in startTunnel, before any log write or other thread starts, when
    /// its own profile lists no groups; read-only afterwards.
    static var groupOverride: String?

    private static let defaultGroupID: String = {
        var id = Bundle.main.bundleIdentifier ?? "com.purkalolka.freeturn"
        if id.hasSuffix(".tunnel") { id.removeLast(".tunnel".count) }
        if id.hasSuffix(".control") { id.removeLast(".control".count) }
        let derived = "group." + id
        let groups = profileAppGroups()
        if groups.contains(derived) { return derived }
        return groups.sorted().first ?? derived
    }()

    /// Human-readable signing/App Group state, shown in the app when the log is empty.
    static var diagnostics: String {
        let hasProfile = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision") != nil
        let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)
        return """
        bundle: \(Bundle.main.bundleIdentifier ?? "?")
        app group: \(groupID)
        profile groups: \(profileAppGroups().isEmpty ? "none (profile \(hasProfile ? "found" : "missing"))" : profileAppGroups().joined(separator: ", "))
        group container: \(container == nil ? "UNAVAILABLE" : "ok")
        """
    }

    static func profileAppGroups() -> [String] {
        guard let path = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision"),
              let raw = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let start = raw.range(of: Data("<?xml".utf8)),
              let end = raw.range(of: Data("</plist>".utf8)),
              start.lowerBound < end.upperBound,
              let plist = try? PropertyListSerialization.propertyList(
                from: raw.subdata(in: start.lowerBound..<end.upperBound), format: nil) as? [String: Any],
              let ents = plist["Entitlements"] as? [String: Any],
              let groups = ents["com.apple.security.application-groups"] as? [String] else { return [] }
        return groups
    }

    /// In-memory copy, served to the app over sendProviderMessage so logs work even
    /// when the App Group container is unavailable.
    private static var memory = ""
    private static var memoryCaptcha = ""

    /// Set by the tunnel extension so the loopback control channel can stream new lines
    /// without reading the file. Called on the SharedLog queue with the absolute UTF-8 offset
    /// of the first byte of `line` in the whole (never-trimmed) log stream.
    static var onWrite: ((String, Int) -> Void)?
    static var onClear: (() -> Void)?

    /// Total bytes ever written since the last clear. Unlike `memory`, this is not trimmed, so
    /// it lets the control channel tell "already in the snapshot" from "new since the snapshot".
    private static var totalWritten = 0

    static func snapshot() -> [String: String] {
        queue.sync {
            ["log": memory, "captcha": memoryCaptcha, "offset": String(totalWritten)]
        }
    }

    static func snapshotCaptcha() -> String {
        queue.sync { memoryCaptcha }
    }

    static func setMemoryCaptcha(_ v: String?) {
        queue.async { memoryCaptcha = v ?? "" }
    }
    static let fileName = "tunnel.log"

    static var fileURL: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: groupID)?
            .appendingPathComponent(fileName)
    }

    private static let queue = DispatchQueue(label: "sharedlog")

    static func write(_ line: String) {
        // Run the redaction before anything leaves this process: the same line goes to the
        // log file in the App Group and to the app over the control channel.
        let safe = Redactor.redact(line)
        queue.async {
            let ts = ISO8601DateFormatter().string(from: Date())
            let entry = "\(ts) \(safe)\n"
            let offset = totalWritten
            totalWritten += entry.utf8.count
            memory += entry
            if memory.count > ControlConfig.logLimit {
                memory = String(memory.suffix(ControlConfig.logLimit / 2))
            }
            onWrite?(entry, offset)
            guard let url = fileURL else { return }
            guard let data = entry.data(using: .utf8) else { return }
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(
                    atPath: url.path, contents: nil,
                    attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            }
        }
    }

    /// Wait for queued lines to reach disk before the tunnel extension exits.
    static func flush() { queue.sync {} }

    static func clear() {
        queue.async {
            memory = ""
            totalWritten = 0
            onClear?()
            guard let url = fileURL else { return }
            try? "".data(using: .utf8)?.write(to: url)
        }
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

    /// Keep the UI cheap even when the retained log grows to hundreds of megabytes.
    static func readTail(maxBytes: UInt64 = 200_000) -> String {
        guard let url = fileURL, let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let end = handle.seekToEndOfFile()
        handle.seek(toFileOffset: end > maxBytes ? end - maxBytes : 0)
        let data = handle.readData(ofLength: Int(min(end, maxBytes)))
        let text = String(decoding: data, as: UTF8.self)
        // A seek into the middle of a line should never show a broken prefix.
        if end > maxBytes, let newline = text.firstIndex(of: "\n") {
            return String(text[text.index(after: newline)...])
        }
        return text
    }

    private static var captchaFileURL: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: groupID)?
            .appendingPathComponent("captcha.url")
    }

    /// Manual-captcha URL published by the extension; empty/nil means nothing to solve.
    static var captchaURL: String? {
        get {
            guard let url = captchaFileURL, let data = try? Data(contentsOf: url),
                  let s = String(data: data, encoding: .utf8), !s.isEmpty else { return nil }
            return s
        }
        set {
            setMemoryCaptcha(newValue)
            guard let url = captchaFileURL else { return }
            if let v = newValue, !v.isEmpty {
                try? v.data(using: .utf8)?.write(to: url)
            } else {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}
