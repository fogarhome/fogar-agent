# Testing and debugging

**SDK Version:** all.

## Keychain status codes

| Status | Meaning |
| --- | --- |
| `errSecSuccess` (0) | OK |
| `errSecItemNotFound` (-25300) | No item matches the query (check service, account, access group, synchronizable) |
| `errSecDuplicateItem` (-25299) | An item with the same primary key exists: update it |
| `errSecInteractionNotAllowed` (-25308) | Device locked and the item's accessibility forbids access, or UI needed but not allowed |
| `errSecMissingEntitlement` (-34018) | Access group not in the entitlements, or missing keychain entitlement (unsigned test hosts; on macOS, the data protection keychain without signing or entitlements) |
| `errSecUserCanceled` (-128) | The person canceled the authentication prompt |
| `errSecAuthFailed` (-25293) | Authentication failed |
| `errSecParam` (-50) | Invalid query (wrong attribute type or combination) |

Get a readable message with `SecCopyErrorMessageString(status, nil)`.

## Common failures

| Symptom | Likely cause |
| --- | --- |
| Item found on iOS, missing on macOS | Missing `kSecUseDataProtectionKeychain`: the item is in a different keychain |
| User still signed in after reinstall | Keychain items survive app deletion on iOS |
| Background task can't read the token | Accessibility `WhenUnlocked` while the device is locked: use `AfterFirstUnlock` for that item |
| Face ID never prompts, read fails | Missing `NSFaceIDUsageDescription`; item saved without `kSecAttrAccessControl`; `LAContext.interactionNotAllowed = true` on the passed context (returns `errSecInteractionNotAllowed`); or the passed context was already evaluated and is reused |
| Protected item unreadable after adding a fingerprint | `.biometryCurrentSet` by design: re-enroll the secret after sign-in |
| Secure Enclave key creation fails in tests | Simulator or Mac without Secure Enclave: check `SecureEnclave.isAvailable` |
| Synced item not found | Query without `kSecAttrSynchronizable` / `kSecAttrSynchronizableAny` |

## Tests

- Wrap keychain access in a protocol; test logic with an in-memory fake. Keychain tests in XCTest/Swift Testing need a host app with the keychain entitlement on iOS.
- Test cryptography with known-answer vectors (RFC or NIST test vectors) and round trips; test tampering (`open` must throw).
- Test on a device for Face ID, Secure Enclave and lock-state behavior; the Simulator can enroll and simulate matching faces, but lock states and Secure Enclave differ.
