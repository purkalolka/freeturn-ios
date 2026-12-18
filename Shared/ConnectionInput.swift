import Foundation

/// Select the pinned mobile core's provider from user-supplied links.
/// The core still parses the share link and validates the finished configuration.
struct ConnectionInput {
    enum Provider: String, Decodable {
        case vk, workspace, direct
    }

    private struct ShareMetadata: Decodable {
        let v: Int
        let provider: Provider
        let vk: String?
    }

    private static let sharePrefix = "freeturn://"
    // The pinned link-to-JSON helper rejects any empty call argument, even in
    // direct mode. This is passed to the pure parser only, then removed from
    // the local JSON before validation, logging, preferences or network use.
    private static let directParserMarker = "no-relay.invalid"

    let shareLink: String
    let provider: Provider
    let callArgument: String
    private let shareProvider: Provider

    var requiresVKAccount: Bool { provider == .vk }

    static func isShareLink(_ text: String) -> Bool { metadata(text) != nil }

    static func isCallInvite(_ text: String) -> Bool {
        guard text.utf8.allSatisfy({ $0 > 0x20 && $0 != 0x7f }),
              text.lowercased().hasPrefix("https://") else { return false }
        return workspaceInvite(text) != nil || validVKCall(text)
    }

    static func usesDirectShare(_ link: String) -> Bool { metadata(link)?.provider == .direct }

    init?(shareLink: String, callLink: String) {
        let share = shareLink.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let meta = Self.metadata(share) else { return nil }
        self.shareLink = share
        self.shareProvider = meta.provider

        if meta.provider == .direct {
            // A saved call field from another profile must not leak into direct mode.
            provider = .direct
            callArgument = Self.directParserMarker
            return
        }

        let supplied = callLink.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawLinks = supplied.isEmpty ? (meta.vk ?? "") : supplied
        let links = rawLinks.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !links.isEmpty else { return nil }
        let workspaceLinks = links.compactMap(Self.workspaceInvite)
        if workspaceLinks.count == links.count {
            provider = .workspace
            callArgument = workspaceLinks.joined(separator: ",")
        } else {
            // Do not mix multiple providers or reinterpret an explicit Workspace
            // profile as VK Calls because of a typo in the invitation.
            guard workspaceLinks.isEmpty, meta.provider == .vk, links.allSatisfy(Self.validVKCall) else { return nil }
            provider = .vk
            callArgument = links.joined(separator: ",")
        }
    }

    func normalizedCoreJSON(_ raw: String) -> String? {
        guard let data = raw.data(using: .utf8),
              var config = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              config["provider"] as? String == shareProvider.rawValue,
              var vk = config["vk"] as? [String: Any] else { return nil }

        config["provider"] = provider.rawValue
        if provider == .direct {
            guard vk["links"] as? [String] == [Self.directParserMarker],
                  var turn = config["turn"] as? [String: Any] else { return nil }
            vk["links"] = [String]()
            config["vk"] = vk
            turn["n"] = 1 // Match Android: one connection when no TURN allocation is used.
            config["turn"] = turn
        }

        guard let encoded = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]),
              let json = String(data: encoded, encoding: .utf8) else { return nil }
        return json
    }

    private static func metadata(_ raw: String) -> ShareMetadata? {
        let link = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard link.hasPrefix(sharePrefix) else { return nil }
        var encoded = String(link.dropFirst(sharePrefix.count)).replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        guard !encoded.isEmpty, encoded.utf8.count <= 131_072 else { return nil }
        encoded += String(repeating: "=", count: (4 - encoded.utf8.count % 4) % 4)
        guard let data = Data(base64Encoded: encoded),
              let meta = try? JSONDecoder().decode(ShareMetadata.self, from: data), meta.v == 1 else { return nil }
        return meta
    }

    private static func workspaceInvite(_ raw: String) -> String? {
        guard var url = URLComponents(string: raw), url.scheme?.lowercased() == "https",
              url.percentEncodedHost?.lowercased() == "calls.myteam.mail.ru",
              url.user == nil, url.password == nil, url.port == nil,
              url.percentEncodedPath.hasPrefix("/join/") else { return nil }
        let code = url.percentEncodedPath.dropFirst("/join/".count)
        guard validCode(code) else { return nil }
        url.scheme = "https"
        return url.string
    }

    private static func validVKCall(_ raw: String) -> Bool {
        if validCode(raw[...]) { return true }
        guard let url = URLComponents(string: raw), url.scheme?.lowercased() == "https",
              let host = url.percentEncodedHost?.lowercased(), url.port == nil,
              ["vk.ru", "vk.com", "m.vk.ru", "m.vk.com", "www.vk.ru", "www.vk.com"].contains(host),
              url.user == nil, url.password == nil, url.percentEncodedPath.hasPrefix("/call/join/") else { return false }
        let code = url.percentEncodedPath.dropFirst("/call/join/".count).prefix(while: { $0 != "/" })
        return validCode(code)
    }

    private static func validCode(_ code: Substring) -> Bool {
        !code.isEmpty && code.utf8.allSatisfy {
            (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0)
                || $0 == 0x2D || $0 == 0x5F
        }
    }
}
