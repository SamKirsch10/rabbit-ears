// AppleTV/RabbitEars/RabbitEars/TopShelfPublisher.swift
import Combine
import Foundation
import Security
import TVServices

/// Copies what the Top Shelf extension needs to reach the server into the app group the two share, then
/// asks the Home Screen to reload the shelf. The extension can't read this app's own defaults or keychain.
enum TopShelfPublisher {
    /// Must match ContentProvider in the extension.
    private static let appGroup = "group.site.kirsch.RabbitEars"
    private static let keychainService = "site.kirsch.RabbitEars.topshelf"
    /// The channel groups the shelf is limited to, chosen in Settings; empty means every channel.
    static let tagsKey = "topShelfSelectedTags"
    private static let mirroredKeys = ["tvhServerURL", "tvhUsername", tagsKey]

    static func publish(onlyIfSettingsChanged: Bool = false) {
        let changed = syncSettings()
        // The guide moves on even when the settings don't, so resign publishes always;
        // activation only publishes if settings actually changed.
        if !onlyIfSettingsChanged || changed {
            TVTopShelfContentProvider.topShelfContentDidChange()
        }
    }

    @discardableResult
    private static func syncSettings() -> Bool {
        guard let shared = UserDefaults(suiteName: appGroup) else { return false }
        var changed = false
        for key in mirroredKeys {
            let newValue = UserDefaults.standard.object(forKey: key)
            let oldValue = shared.object(forKey: key)
            if (oldValue as? NSObject) != (newValue as? NSObject) {
                changed = true
                if let newValue {
                    shared.set(newValue, forKey: key)
                } else {
                    shared.removeObject(forKey: key)
                }
            }
        }
        if storePasswordIfChanged(KeychainStore.get(forKey: "tvhPassword")) {
            changed = true
        }
        return changed
    }

    private static func storePasswordIfChanged(_ password: String) -> Bool {
        let existing = readStoredPassword()
        if password.isEmpty {
            guard existing != nil else { return false }
            SecItemDelete(passwordQuery as CFDictionary)
            return true
        }
        guard existing != password else { return false }
        SecItemDelete(passwordQuery as CFDictionary)
        var attributes = passwordQuery
        attributes[kSecValueData as String] = Data(password.utf8)
        // Readable by the extension while the Apple TV sits at the Home Screen, not only after unlock.
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(attributes as CFDictionary, nil)
        return true
    }

    private static var passwordQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: "tvhPassword",
            kSecAttrAccessGroup as String: appGroup
        ]
    }

    private static func readStoredPassword() -> String? {
        var query = passwordQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// A channel to open in live view, set when the app is opened from a Top Shelf tile
/// (rabbitears://live/<channel uuid>) and cleared once the guide has opened it.
final class DeepLinkRouter: ObservableObject {
    static let shared = DeepLinkRouter()

    @Published var liveChannelID: String?

    @discardableResult
    func handle(_ url: URL) -> Bool {
        guard url.scheme == "rabbitears", url.host == "live",
              let channelID = url.pathComponents.dropFirst().first, !channelID.isEmpty else { return false }
        liveChannelID = channelID
        return true
    }
}
