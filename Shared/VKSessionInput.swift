import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Ephemeral data supplied only by the user's current, dedicated VK sign-in view.
/// Transport it through NetworkExtension's start options, never profiles or the control socket.
struct VKSessionInput {
    private static let cookieKey = "FreeTurnVKCookieHeader"
    private static let userAgentKey = "FreeTurnVKUserAgent"
    private static let tokenHost = "login.vk.ru"
    // The pinned client recognises remixsid (account) and remixnsid (session companion).
    // Do not export preferences, analytics or unrelated cookies even on these hosts.
    private static let allowedNames: Set<String> = ["remixsid", "remixnsid"]

    let cookieHeader: String
    let userAgent: String

    init?(cookieHeader: String, userAgent: String) {
        let agent = userAgent.trimmingCharacters(in: .whitespaces)
        guard !agent.isEmpty, agent.utf8.count <= 512,
              agent.utf8.allSatisfy({ (0x20...0x7E).contains($0) }),
              cookieHeader.utf8.count <= 8_192 else { return nil }

        var signedIn = false
        var names = Set<String>()
        var normalized: [String] = []
        for field in cookieHeader.split(separator: ";", omittingEmptySubsequences: false) {
            let pair = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { return nil }
            let name = String(pair[0]).trimmingCharacters(in: .whitespaces)
            let value = String(pair[1])
            guard Self.allowedNames.contains(name), Self.validValue(value),
                  names.insert(name.lowercased()).inserted else { return nil }
            if name == "remixsid" {
                signedIn = value.utf8.count >= 10 && value.caseInsensitiveCompare("DELETED") != .orderedSame
            }
            normalized.append("\(name)=\(value)")
        }
        // remixnsid is also issued to guests; it is not an authenticated user session.
        guard signedIn else { return nil }
        self.cookieHeader = normalized.joined(separator: "; ")
        self.userAgent = agent
    }

    var startOptions: [String: NSObject] {
        [Self.cookieKey: cookieHeader as NSString, Self.userAgentKey: userAgent as NSString]
    }

    static func hasInput(_ options: [String: NSObject]?) -> Bool {
        options?[cookieKey] != nil || options?[userAgentKey] != nil
    }

    init?(startOptions: [String: NSObject]?) {
        guard let header = startOptions?[Self.cookieKey] as? String,
              let agent = startOptions?[Self.userAgentKey] as? String else { return nil }
        self.init(cookieHeader: header, userAgent: agent)
    }

    static func signInPageAllowed(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host?.lowercased() else { return false }
        // VK ID uses these first-party redirects; never follow arbitrary HTTPS navigation
        // inside a credential-collecting web view.
        return ["vk.ru", "vk.com", "vk.id", "vk-portal.net"].contains {
            host == $0 || host.hasSuffix("." + $0)
        }
    }

    /// Keep only root-path, secure cookies that belong to the core's fixed VK token endpoint.
    /// Prefer a host cookie over a parent-domain cookie with the same name.
    static func fromWebCookies(_ cookies: [HTTPCookie], userAgent: String, now: Date = Date()) -> Self? {
        var scoped: [String: (name: String, value: String, priority: Int)] = [:]
        for cookie in cookies {
            let domain = cookie.domain.lowercased()
            let bare = domain.hasPrefix(".") ? String(domain.dropFirst()) : domain
            guard cookie.isSecure, cookie.path == "/", (cookie.expiresDate ?? .distantFuture) > now,
                  allowedNames.contains(cookie.name), validValue(cookie.value),
                  (bare == tokenHost || domain == ".vk.ru") else { continue }
            let key = cookie.name.lowercased()
            let priority = bare == tokenHost ? 2 : 1
            if (scoped[key]?.priority ?? 0) <= priority {
                scoped[key] = (name: cookie.name, value: cookie.value, priority: priority)
            }
        }
        let header = scoped.keys.sorted().compactMap { key in
            scoped[key].map { "\($0.name)=\($0.value)" }
        }.joined(separator: "; ")
        return Self(cookieHeader: header, userAgent: userAgent)
    }

    private static func validValue(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.allSatisfy {
            $0 == 0x21 || (0x23...0x2B).contains($0) || (0x2D...0x3A).contains($0)
                || (0x3C...0x5B).contains($0) || (0x5D...0x7E).contains($0)
        }
    }
}
