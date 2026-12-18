import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@main
struct VKSessionInputRegression {
    private static let ua = "Test WebKit/1.0"
    private static var passed = 0

    private static func expect(_ result: @autoclosure () -> Bool, _ why: String) {
        guard result() else { fatalError(why) }
        passed += 1
    }

    private static func cookie(_ name: String, _ value: String, _ domain: String = ".vk.ru",
                               _ path: String = "/", secure: Bool = true, expired: Bool = false) -> HTTPCookie {
        var p: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .domain: domain, .path: path]
        if secure { p[.secure] = "TRUE" }
        if expired { p[.expires] = Date(timeIntervalSince1970: 1) }
        return HTTPCookie(properties: p)!
    }

    static func main() {
        let session = cookie("remixsid", "synthetic-base-1234")
        let hostSession = cookie("remixsid", "synthetic-host-1234", "login.vk.ru")
        let companion = cookie("remixnsid", "synthetic-companion")
        let unrelated = cookie("analytics", "synthetic-private")
        let foreign = cookie("remixsid", "foreign-value-1234", ".vk.com")
        let hostOnly = cookie("remixsid", "host-only-1234", "vk.ru")
        let wrongPath = cookie("remixsid", "path-only-1234", ".vk.ru", "/nested")
        let expired = cookie("remixsid", "expired-value-1234", expired: true)
        let insecure = cookie("remixsid", "insecure-value-1234", secure: false)
        let login = VKSessionInput.fromWebCookies([hostSession, session, companion, unrelated, foreign], userAgent: ua)
        expect(login?.cookieHeader == "remixnsid=synthetic-companion; remixsid=synthetic-host-1234",
               "export only scoped session cookies and prefer exact host")
        expect(VKSessionInput.fromWebCookies([foreign, hostOnly, wrongPath, expired, insecure, companion],
                                              userAgent: ua) == nil,
               "other hosts, path-specific, expired, insecure and guest cookies cannot sign in")
        expect(VKSessionInput(startOptions: login?.startOptions)?.cookieHeader == login?.cookieHeader,
               "NSObjects round trip through provider start options")
        expect(!VKSessionInput.hasInput(nil), "on-demand start without options doesn't replace disk session")
        expect(VKSessionInput.hasInput(login?.startOptions), "explicit start supplies session options")
        expect(VKSessionInput(cookieHeader: "remixsid=DELETED", userAgent: ua) == nil, "no deleted session")
        expect(VKSessionInput(cookieHeader: "remixsid=synthetic-base-1234; remixsid=other-1234",
                              userAgent: ua) == nil, "duplicates refused")
        expect(VKSessionInput(cookieHeader: "remixsid=synthetic-base-1234\r\nCookie: x", userAgent: ua) == nil,
               "control characters in Cookie refused")
        expect(VKSessionInput(cookieHeader: "remixsid=synthetic-base-1234", userAgent: "bad\r\nua") == nil,
               "control characters in UA refused")
        expect(VKSessionInput(cookieHeader: "remixsid=" + String(repeating: "a", count: 8_201),
                              userAgent: ua) == nil, "bounded options")
        expect(VKSessionInput(cookieHeader: "remixsid=synthetic-base-1234; unrelated=1", userAgent: ua) == nil,
               "do not reintroduce unrelated cookies via malicious/invalid options")
        expect(VKSessionInput.signInPageAllowed(URL(string: "https://id.vk.ru/account/")!), "official entry point")
        expect(VKSessionInput.signInPageAllowed(URL(string: "https://vk-portal.net")!), "VK ID redirect")
        expect(!VKSessionInput.signInPageAllowed(URL(string: "https://vk.ru.example.org/")!), "no suffix ambiguity")
        expect(!VKSessionInput.signInPageAllowed(URL(string: "https://evil@vk.ru/")!), "no user info")
        expect(!VKSessionInput.signInPageAllowed(URL(string: "https://id.vk.ru:8080/")!), "HTTPS default port only")
        expect(!VKSessionInput.signInPageAllowed(URL(string: "http://id.vk.ru/")!), "no plaintext login")
        exerciseConnections()
        print("\(passed) VK session and connection input tests passed")
    }

    private static func share(_ provider: String, inlineCall: String? = nil) -> String {
        var fields: [String: Any] = ["v": 1, "provider": provider, "peer": "192.0.2.1:56000"]
        fields["vk"] = inlineCall
        let json = try! JSONSerialization.data(withJSONObject: fields)
        return "freeturn://" + json.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func exerciseConnections() {
        let vkShare = share("vk")
        let vcInvite = "https://vk.ru/call/join/Fixture-VK_123?from=test"
        let wsInvite = "https://calls.myteam.mail.ru/join/Fixture_WS-123"
        let vk = ConnectionInput(shareLink: vkShare, callLink: vcInvite)
        expect(vk?.provider == .vk && vk?.requiresVKAccount == true, "VK Calls asks for user's account")
        let ws = ConnectionInput(shareLink: vkShare, callLink: wsInvite)
        expect(ws?.provider == .workspace && ws?.requiresVKAccount == false, "official WorkSpace invite overrides generic VK")
        expect(ConnectionInput(shareLink: share("workspace", inlineCall: wsInvite), callLink: "")?.provider == .workspace,
               "embedded WorkSpace link is supported")
        expect(ConnectionInput(shareLink: vkShare, callLink: vcInvite + "," + wsInvite) == nil, "don't mix providers")
        expect(ConnectionInput(shareLink: share("workspace"), callLink: vcInvite) == nil, "don't silently fall back to VK")
        expect(ConnectionInput(shareLink: vkShare, callLink: "") == nil, "never turn a missing invite into direct")
        expect(ConnectionInput(shareLink: vkShare, callLink: "https://calls.myteam.mail.ru.example/join/x") == nil,
               "don't classify a lookalike WorkSpace host")
        expect(ConnectionInput(shareLink: vkShare, callLink: "https://calls.myteam.mail.ru/join/foo%2Fbar") == nil,
               "reject encoded WorkSpace path separator")
        expect(ConnectionInput(shareLink: vkShare, callLink: "https://u@calls.myteam.mail.ru/join/x") == nil,
               "reject WorkSpace credentials in URL")
        expect(ConnectionInput(shareLink: vkShare, callLink: "https://calls.myteam.mail.ru:443/join/x") == nil,
               "require exact core WorkSpace host (no port)")
        expect(ConnectionInput(shareLink: share("other"), callLink: "") == nil, "unsupported provider stays invalid")
        let direct = ConnectionInput(shareLink: share("direct"), callLink: "")
        expect(direct?.provider == .direct && direct?.requiresVKAccount == false, "explicit direct profile needs no invite")
        let parsed = "{\"provider\":\"direct\",\"vk\":{\"links\":[\"no-relay.invalid\"]},\"turn\":{\"n\":12}}"
        let normalized = direct?.normalizedCoreJSON(parsed) ?? ""
        expect(!normalized.contains("no-relay.invalid") && normalized.contains("\"n\":1") && normalized.contains("\"links\":[]"),
               "remove direct parser marker before validation and use one direct stream")
        expect(direct?.normalizedCoreJSON(parsed.replacingOccurrences(of: "\"direct\"", with: "\"vk\"")) == nil,
               "decoded core provider must match the share before a direct start")
        let wsParsed = "{\"provider\":\"vk\",\"vk\":{\"links\":[\"\(wsInvite)\"]}}"
        expect(ws?.normalizedCoreJSON(wsParsed)?.contains("\"provider\":\"workspace\"") == true,
               "select WorkSpace in the exact JSON fed to ValidateConfig and StartTunnel")
    }
}
