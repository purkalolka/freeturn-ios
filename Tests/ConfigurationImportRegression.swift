import Foundation

@main
enum ConfigurationImportRegression {
    static func main() {
        var count = 0
        func check(_ input: String, _ expected: ConfigurationImport?, _ label: String) {
            guard ConfigurationImport(input) == expected else { fatalError(label) }
            count += 1
        }
        let wg = """
        # synthetic profile
        [Interface]
        PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAE=
        Address = 10.1.0.2/32

        [Peer]
        PublicKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAI=
        AllowedIPs = 0.0.0.0/0
        Endpoint = 192.0.2.1:51820
        """
        let data = try! JSONSerialization.data(withJSONObject: [
            "v": 1, "provider": "vk", "wg": wg, "vk": "https://vk.com/call/join/test"
        ])
        let share = "freeturn://" + data.base64EncodedString()
        let urlSafe = share.replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")
        check("  " + share + "\n", .share(share), "embedded WireGuard")
        check(urlSafe, .share(urlSafe), "unpadded FreeTurn")
        check("freeturn://foo", nil, "invalid share")
        check("https://vk.com/call/join/Test-1", .call("https://vk.com/call/join/Test-1"), "VK invite")
        check("https://calls.myteam.mail.ru/join/Test-1", .call("https://calls.myteam.mail.ru/join/Test-1"), "WorkSpace invite")
        check("https://vk.com.example.org/call/join/Test", nil, "untrusted HTTPS")
        check("https://vk.com@evil.example/call/join/Test", nil, "spoofed HTTPS credentials")
        check("https://vk.com/call/join/Test\n[Interface]\n[Peer]", nil, "mixed payload")
        check(wg, .wireGuard(wg), "WireGuard")
        check("\u{FEFF}" + wg.replacingOccurrences(of: "\n", with: "\r\n"), .wireGuard(wg), "BOM and CRLF")
        let awg = wg.replacingOccurrences(of: "Address =", with: "Jc = 4\nAddress =")
        check(awg, .wireGuard(awg), "AmneziaWG options preserved")
        check(wg.replacingOccurrences(of: "[Peer]", with: "# [Peer]"), nil, "missing peer section")
        check(wg + "\0", nil, "NUL rejected")
        check(String(repeating: "a", count: 131_101), nil, "oversized input")
        print("\(count) configuration import tests passed")
    }
}
