# Keychain

**SDK Version:** `SecItem*`: all platforms. `kSecUseDataProtectionKeychain`: macOS 10.15. `kSecAttrSynchronizable`: iOS 7, macOS 10.9.

## Store, read, update, delete

```swift
import Foundation
import Security

// `nonisolated` keeps these off the main actor under default MainActor isolation (Swift 6.1+).
nonisolated enum KeychainError: Error { case unexpectedStatus(OSStatus), notFound }

nonisolated struct TokenStore: Sendable {
    let service = "com.example.app.auth"

    private func baseQuery(account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account,
         kSecUseDataProtectionKeychain as String: true]   // macOS: use the iOS-style keychain
    }

    func save(_ data: Data, account: String) throws {
        let attributes: [String: Any] = [kSecValueData as String: data]
        var status = SecItemUpdate(baseQuery(account: account) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = baseQuery(account: account)
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
    }

    func read(account: String) throws -> Data {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status != errSecItemNotFound else { throw KeychainError.notFound }
        guard status == errSecSuccess, let data = result as? Data else { throw KeychainError.unexpectedStatus(status) }
        return data
    }

    /// Async entry point for UI code: runs on the concurrent pool, never on the main actor.
    @concurrent func readAsync(account: String) async throws -> Data {
        try read(account: account)
    }

    func delete(account: String) throws {
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.unexpectedStatus(status) }
    }
}
```

## Rules

- **Identify an item by its primary key**: for generic passwords, `kSecAttrService` + `kSecAttrAccount` (+ access group, + synchronizable). Adding the same key twice returns `errSecDuplicateItem`: update instead (above).
- **Accessibility** (`kSecAttrAccessible`) decides when the item can be read and whether it leaves the device:
  - `WhenUnlocked` (default): only while unlocked.
  - `AfterFirstUnlock`: also in the background after the first unlock; use for items background tasks need.
  - `WhenPasscodeSetThisDeviceOnly`: only on devices with a passcode; deleted if the passcode is removed.
  - `…ThisDeviceOnly` variants never move to another device through backups or sync.
  - Reading a `WhenUnlocked` item while locked returns `errSecInteractionNotAllowed`: handle it in background code.
- **macOS**: set `kSecUseDataProtectionKeychain: true` to use the same keychain as iOS (accessibility classes, access groups). Without it, items go to the legacy file-based keychain with different behavior. The data protection keychain needs a signed app with an application identifier or keychain access group entitlement: command-line tools and unsigned targets get `errSecMissingEntitlement` (-34018).
- **Sharing**: share items between your apps and extensions with the Keychain Sharing capability (`keychain-access-groups`) or an App Group, and set `kSecAttrAccessGroup`; without it, items go to the default group (the first in the entitlement).
- **iCloud Keychain sync**: set `kSecAttrSynchronizable: true` (not compatible with `…ThisDeviceOnly`, with `kSecAttrAccessControl` items, or with Secure Enclave key blobs, which are device-bound). Queries that must find synced and local items use `kSecAttrSynchronizableAny`. Only sync what the person would expect on their other devices. tvOS accepts `kSecAttrSynchronizable` but never syncs.
- **Items survive app deletion on iOS**: if a fresh install must start signed out, clear your items on first launch (detect it with a flag in `UserDefaults`, which is deleted with the app), but only this device's items: never delete synchronizable items in this wipe, or you sign the person out on all their devices (deleting a synchronizable item affects every copy).
- **Concurrency (Swift 6)**: `SecItem*` functions are thread-safe and synchronous. Keep the store `Sendable` (no mutable state). New Xcode projects default to MainActor isolation and `NonisolatedNonsendingByDefault`: there, mark the store `nonisolated` and expose blocking calls as `@concurrent func … async throws` (Swift 6.2), or put them on a dedicated actor. A plain `nonisolated async` function runs on the caller's actor in that mode, so it would still block the main thread while Face ID shows. Don't carry an `LAContext` (not `Sendable`) across isolation domains; create it in the function that uses it.
- **Tokens**: store refresh tokens in the keychain; keep short-lived access tokens in memory when you can.
