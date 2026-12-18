import Foundation

/// QR codes carry the original text, not a separate FreeTurn encoding.
enum ConfigurationImport: Equatable {
    case share(String)
    case call(String)
    case wireGuard(String)

    var title: String {
        switch self {
        case .share: return "Import FreeTurn link?"
        case .call: return "Import call invite?"
        case .wireGuard: return "Import WireGuard configuration?"
        }
    }

    var message: String {
        switch self {
        case .share: return "This replaces the current FreeTurn link. Check the connection details before starting VPN."
        case .call: return "This switches to the FreeTurn form and replaces its call invite. A FreeTurn link is still needed."
        case .wireGuard: return "This selects direct WireGuard or AmneziaWG, without VK or a TURN relay. Import only from a source you trust."
        }
    }

    init?(_ raw: String) {
        guard raw.utf8.count <= 131_100 else { return nil }
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.contains("\0") else { return nil }
        if ConnectionInput.isShareLink(text) { self = .share(text); return }
        if ConnectionInput.isCallInvite(text) { self = .call(text); return }

        text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = text.split(separator: "\n").map {
            $0.prefix(while: { $0 != "#" && $0 != ";" }).trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
        guard lines.first?.lowercased() == "[interface]",
              lines.contains(where: { $0.lowercased() == "[peer]" }) else { return nil }
        self = .wireGuard(text)
    }
}
