import Foundation
import Mobile

enum VKSessionStore {
    /// The tunnel owns the core session. It stays in the extension's private
    /// data container, not the shared log group, a network profile, or backups.
    static func prepare(startOptions: [String: NSObject]?) throws {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw failure("Cannot prepare the private VK session directory.")
        }
        var state = support.appendingPathComponent("FreeTurnState", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([
                .posixPermissions: 0o700,
                .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
            ], ofItemAtPath: state.path)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try state.setResourceValues(values)
        } catch {
            throw failure("Cannot protect the private VK session directory.")
        }
        MobileSetStateDir(state.path)

        guard VKSessionInput.hasInput(startOptions) else { return }
        guard let session = VKSessionInput(startOptions: startOptions) else {
            throw failure("The VK sign-in session is invalid. Sign in again.")
        }
        var error: NSError?
        let accepted = MobileSetVKSession(session.cookieHeader, session.userAgent, &error)
        guard accepted, error == nil else {
            // Error text from a credential parser must not be sent to logs or UI.
            throw failure("The VK session could not be saved. Sign in again.")
        }
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "FreeTurn.VKSignIn", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
