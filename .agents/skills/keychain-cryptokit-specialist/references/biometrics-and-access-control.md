# Biometrics and access control

**SDK Version:** `LAContext`: iOS 8, macOS 10.10, watchOS 3, visionOS 1. `SecAccessControlCreateWithFlags`: iOS 8, macOS 10.10. `.biometryCurrentSet`: iOS 11.3, macOS 10.13.4. Async `evaluatePolicy(_:localizedReason:)`: iOS 15, macOS 12. `LAContext.domainState` / `stateHash`: iOS 18, macOS 15, visionOS 2 (not watchOS). Companion policies: iOS 18, macOS 15 only. `LAEnvironment`: iOS 18, macOS 15, visionOS 2, watchOS 11. `LARight`: iOS 16, macOS 13. SwiftUI `LocalAuthenticationView`: macOS 13 only.

## Protect a secret with biometrics

```swift
import Foundation
import LocalAuthentication
import Security

nonisolated func saveProtected(_ secret: Data, account: String) throws {
    // The accessibility below requires a passcode: check first, or SecItemAdd fails after the delete.
    guard LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
        throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecNotAvailable))
    }
    var error: Unmanaged<CFError>?
    guard let access = SecAccessControlCreateWithFlags(
        nil,
        kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
        .biometryCurrentSet,              // invalidated when biometric enrollment changes
        &error) else { throw error!.takeRetainedValue() as Error }

    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.example.app.vault",
        kSecAttrAccount as String: account,
        kSecUseDataProtectionKeychain as String: true,
        kSecAttrAccessControl as String: access,   // replaces kSecAttrAccessible
        kSecValueData as String: secret]
    // Delete the old item first (no prompt): SecItemUpdate on a protected item would require authentication.
    let primaryKey: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.example.app.vault",
        kSecAttrAccount as String: account,
        kSecUseDataProtectionKeychain as String: true]
    SecItemDelete(primaryKey as CFDictionary)
    let status = SecItemAdd(query as CFDictionary, nil)
    guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
}

@concurrent func readProtected(account: String) async throws -> Data {   // never on the main actor
    let context = LAContext()
    context.localizedReason = "Unlock your vault"
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.example.app.vault",
        kSecAttrAccount as String: account,
        kSecUseDataProtectionKeychain as String: true,
        kSecUseAuthenticationContext as String: context,
        kSecReturnData as String: true]
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)   // blocks while Face ID shows
    guard status == errSecSuccess, let data = result as? Data else {
        throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))   // errSecUserCanceled, errSecAuthFailed, …
    }
    return data
}
```

Delete-then-add isn't atomic: if `SecItemAdd` fails, the old secret is gone. Treat that as signed out or re-enrollment.

## Access control flags

- `.biometryCurrentSet`: Face ID, Touch ID or Optic ID; the item becomes unreadable if enrollment changes (a new face or finger was added). Best for high-value secrets.
- `.biometryAny`: survives enrollment changes.
- `.userPresence`: biometrics with passcode fallback. `.devicePasscode`: passcode only.
- Combine with `.or` / `.and`; add `.privateKeyUsage` for Secure Enclave keys (`cryptokit.md`).

## LAContext

- **Usage description**: `NSFaceIDUsageDescription` is required in Info.plist for apps that use Face ID; without it Face ID evaluation fails (and the app can be terminated).
- Check availability with `canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error:)` and read `biometryType` (`.faceID`, `.touchID`, `.opticID`) to label the UI.
- `.deviceOwnerAuthentication` allows the passcode fallback; `.deviceOwnerAuthenticationWithBiometrics` doesn't.
- `evaluatePolicy` returning `true` is only a UI signal: an attacker with a debugger can flip it. Protect data with the keychain item's access control instead.
- **Reuse one authentication** for one operation that needs several keychain calls: pass the same `LAContext` with `kSecUseAuthenticationContext`. Two separate user actions should authenticate twice.
- `touchIDAuthenticationAllowableReuseDuration` reuses a recent Touch ID device unlock (documented for Touch ID; capped by `LATouchIDAuthenticationMaximumAllowableReuseDuration`; not on watchOS); keep it 0 for sensitive actions.
- Detect enrollment changes with `context.domainState.biometry.stateHash` (iOS 18; `Data?`, `nil` when nothing is enrolled, so compare including `nil`) or `evaluatedPolicyDomainState` (deprecated in iOS 18).
- `kSecUseOperationPrompt` is deprecated: set `LAContext.localizedReason` instead.

## Known 26.x issue

Developers report (Apple Developer Forums thread 814261) that since iOS 26.1, two biometry-protected private-key operations in quick succession can freeze the Face ID screen; spacing the operations (about 10 seconds) avoids it, with no Apple response at the time of writing; file a Feedback with a sysdiagnose if you hit it. Avoid back-to-back protected operations where one would do.
