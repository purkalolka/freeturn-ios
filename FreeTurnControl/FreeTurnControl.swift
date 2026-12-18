import AppIntents
import NetworkExtension
import SwiftUI
import WidgetKit

/// Control Center toggle for the FreeTurn VPN. It only starts/stops the tunnel that the
/// app configured earlier (the saved NETunnelProviderManager), so the VPN has to be
/// started from the app at least once.
let controlKind = "FreeTurnToggle"

struct FreeTurnVPNError: Error, CustomLocalizedStringResourceConvertible {
    let localizedStringResource: LocalizedStringResource
}

private func loadManager() async throws -> NETunnelProviderManager {
    let managers = try await NETunnelProviderManager.loadAllFromPreferences()
    var appId = Bundle.main.bundleIdentifier ?? ""
    if appId.hasSuffix(".control") { appId.removeLast(".control".count) }
    let m = managers.first { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == appId + ".tunnel" }
        ?? managers.first
    guard let m = m else {
        throw FreeTurnVPNError(localizedStringResource: "Open FreeTurn and start the VPN once first")
    }
    return m
}

struct ToggleVPNIntent: SetValueIntent {
    static let title: LocalizedStringResource = "FreeTurn VPN"

    @Parameter(title: "Enabled")
    var value: Bool

    func perform() async throws -> some IntentResult {
        let m = try await loadManager()
        if value {
            m.isEnabled = true
            // Same policy as the app: restore the tunnel automatically after a crash,
            // jetsam or reboot instead of leaving the VPN silently down.
            m.isOnDemandEnabled = true
            let keepAlive = NEOnDemandRuleConnect()
            keepAlive.interfaceTypeMatch = .any
            m.onDemandRules = [keepAlive]
            try await m.saveToPreferences()
            try await m.loadFromPreferences()
            guard let session = m.connection as? NETunnelProviderSession else {
                throw FreeTurnVPNError(localizedStringResource: "FreeTurn VPN session unavailable")
            }
            try session.startTunnel(options: ["freeTurnUserInitiated": NSNumber(value: true)])
        } else {
            // On-demand first: otherwise the system starts the tunnel again right away.
            m.isOnDemandEnabled = false
            try await m.saveToPreferences()
            m.connection.stopVPNTunnel()
        }
        return .result()
    }
}

struct VPNValueProvider: ControlValueProvider {
    var previewValue: Bool { false }

    func currentValue() async throws -> Bool {
        guard let m = try? await loadManager() else { return false }
        switch m.connection.status {
        case .connected, .connecting, .reasserting: return true
        default: return false
        }
    }
}

struct FreeTurnControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: controlKind, provider: VPNValueProvider()) { isOn in
            ControlWidgetToggle("FreeTurn", isOn: isOn, action: ToggleVPNIntent()) { on in
                // Custom symbol templates (Assets.xcassets/*.symbolset): Control Center does not
                // render plain images. Falls back to an SF Symbol if the asset is missing.
                let asset = on ? "FreeTurnLogoOn" : "FreeTurnLogoOff"
                if UIImage(named: asset) != nil {
                    Label(on ? "On" : "Off", image: asset)
                } else {
                    Label(on ? "On" : "Off", systemImage: on ? "diamond.inset.filled" : "diamond")
                }
            }
        }
        .displayName("FreeTurn VPN")
        .description("Turn the FreeTurn VPN on or off.")
    }
}

@main
struct FreeTurnControlBundle: WidgetBundle {
    var body: some Widget {
        FreeTurnControl()
    }
}
