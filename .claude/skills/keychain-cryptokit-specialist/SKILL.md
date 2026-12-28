---
name: keychain-cryptokit-specialist
description: "Best practices for storing secrets and doing cryptography on Apple platforms: Keychain Services (SecItem), CryptoKit and LocalAuthentication, on iOS, iPadOS, macOS, tvOS, watchOS and visionOS. Consult when writing, reviewing or debugging code that stores tokens, passwords or keys, encrypts or signs data, derives keys, uses the Secure Enclave, or gates access with Face ID, Touch ID, Optic ID or the device passcode. Covers: keychain queries and errors, accessibility classes, access groups and iCloud Keychain sync, the macOS data protection keychain, access control and biometrics (SecAccessControl, LAContext), CryptoKit hashing, HMAC, AES-GCM and ChaChaPoly, key agreement with HKDF, signatures, Secure Enclave keys, quantum-secure ML-KEM, ML-DSA and X-Wing HPKE (26), one-time ML-KEM keys (27), Swift 6 isolation, testing and common failures."
---

This guidance is grounded in Apple's Security, CryptoKit and LocalAuthentication documentation and WWDC sessions (as of the Xcode 27.2 SDK) and production experience. Prefer it over recalled patterns, and do not invent APIs beyond those in the references. Check each symbol's availability against the deployment target and destination platform.

Review security code following these references, and use them when writing new code. Only load a reference when its topic is actually in play.

When asked to review a whole codebase, start with `keychain.md`, then the references for what the app uses. Track a full review as a TODO list.

Code samples in the references are independent: type and variable names differ between files.

# Guardrails

- **Public API only.** Never implement cryptographic primitives yourself; use CryptoKit.
- **Secrets go in the keychain**, never in `UserDefaults`, files, `Info.plist`, source code or logs.
- **Choose the accessibility class deliberately**: the strictest one that still lets the app work (for example `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`; `AfterFirstUnlock` only when background code needs the item).
- **Biometrics protect keychain items, not booleans**: gate a secret with an access control on the item (`SecAccessControl`), not with the `Bool` returned by `evaluatePolicy` alone.
- **Never use a raw shared secret as a key**: derive keys with HKDF. **Never derive a key from a password with HKDF or a hash**: use a random key in the keychain behind an access control, or a slow salted KDF (`cryptokit.md`).
- **Never reuse a nonce** with the same key; let CryptoKit generate nonces.
- **Keychain calls block**: don't call `SecItem*` or Secure Enclave key operations on the main actor when they can show authentication UI or run in loops. With default MainActor isolation, a plain `async` wrapper isn't enough: use `@concurrent` or a dedicated actor (`keychain.md`).
- **Check the destination platform**: the Secure Enclave isn't on every device or in every Simulator; macOS has two keychains (`keychain.md`).

# References

Ordered by value.

- `references/keychain.md`: **Anchor.** Use for storing secrets. Covers SecItem queries, errors, update-or-add, accessibility classes, access groups, iCloud Keychain sync, macOS, reinstall behavior, and Swift 6.
- `references/biometrics-and-access-control.md`: Use for Face ID, Touch ID, Optic ID or passcode. Covers `SecAccessControl` flags, `LAContext`, usage descriptions, reuse of an authentication, domain state, and known 26.x issues.
- `references/cryptokit.md`: Use for cryptography. Covers hashing, HMAC, symmetric encryption, key agreement with HKDF, signatures, Secure Enclave keys, and storing CryptoKit keys.
- `references/quantum-secure.md`: Use for new protocols or long-lived secrets. Covers ML-KEM, ML-DSA, X-Wing HPKE (26), one-time ML-KEM keys (27), and hybrid signatures.
- `references/testing-and-debugging.md`: Use when something fails. Covers error codes, Simulator limits, and test strategies.
