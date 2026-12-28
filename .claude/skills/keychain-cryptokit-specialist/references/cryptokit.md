# CryptoKit

**SDK Version:** CryptoKit: iOS 13, macOS 10.15, tvOS 13, watchOS 6, visionOS 1. `HPKE`: iOS 17, macOS 14, tvOS 17, watchOS 10, visionOS 1. SHA-3 (`SHA3_256` …): 26. Secure Enclave keys: devices with a Secure Enclave (`SecureEnclave.isAvailable`).

## Hashing and authentication

- Integrity of data you control: `SHA256.hash(data:)`. Not for passwords: hash passwords on the server with a password hashing function, never with plain SHA-2.
- Authenticity with a shared key: `HMAC<SHA256>.authenticationCode(for:using:)`; verify with `HMAC<SHA256>.isValidAuthenticationCode(_:authenticating:using:)` (constant time), never with `==` on bytes.
- `Insecure.MD5` and `Insecure.SHA1` only for legacy interoperability.

## Symmetric encryption

```swift
import CryptoKit

let key = SymmetricKey(size: .bits256)                     // store it in the keychain
let sealed = try AES.GCM.seal(plaintext, using: key, authenticating: header)
let combined = sealed.combined!                              // nonce + ciphertext + tag (non-nil with the default 12-byte nonce)

let box = try AES.GCM.SealedBox(combined: combined)
let decrypted = try AES.GCM.open(box, using: key, authenticating: header)   // throws on tampering
```

- AES-GCM or ChaChaPoly: both authenticated. Let `seal` generate the nonce.
- With AES-GCM random nonces, rotate the key well before 2^32 messages per key (for example a key per file or per session, derived with HKDF and a unique `info`).
- Encrypting files: prefer the system's data protection (`FileProtectionType.complete`) unless the data leaves the device or needs a separate key.

## Key agreement and derivation

```swift
let mine = Curve25519.KeyAgreement.PrivateKey()
let shared = try mine.sharedSecretFromKeyAgreement(with: theirPublicKey)
let key = shared.hkdfDerivedSymmetricKey(using: SHA256.self,
                                         salt: salt,
                                         sharedInfo: Data("com.example.chat v1".utf8),
                                         outputByteCount: 32)
```

Never use a `SharedSecret` directly.

**Key agreement alone doesn't authenticate the peer**: verify `theirPublicKey` before use (a signature over it with a long-term key you already trust, a pinned key, or a certificate), and bind both public keys into the HKDF `sharedInfo`. HPKE base mode (`init(recipientKey:ciphersuite:info:)`) doesn't authenticate the sender: use the `authenticatedBy:` variant, or sign the ciphertext, when the recipient must know who sent it.

**HKDF is only for high-entropy input** (a shared secret or a random key), never for a password or PIN. CryptoKit has no password-based KDF: prefer a random `SymmetricKey` stored in the keychain behind an access control (`.userPresence` / `.devicePasscode`). If a key must come from a password, use a slow, salted KDF such as `CCKeyDerivationPBKDF` (CommonCrypto, PBKDF2-HMAC-SHA256) with a random 16-byte salt stored alongside and iterations calibrated to about 100 ms or more. For encrypting to a public key, prefer `HPKE` (iOS 17) over a hand-assembled agreement + AEAD.

## Signatures

- `Curve25519.Signing` (Ed25519) or `P256.Signing` (ECDSA): `privateKey.signature(for:)`, `publicKey.isValidSignature(_:for:)`.
- Interoperate with servers: P-256 public keys export as `x963Representation`, `derRepresentation`, `pemRepresentation`.

## Secure Enclave keys

```swift
import CryptoKit
import Security

guard SecureEnclave.isAvailable else { /* fall back or refuse */ return }
var error: Unmanaged<CFError>?
let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                             [.privateKeyUsage, .biometryCurrentSet], &error)!
let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access)
let blob = key.dataRepresentation      // an opaque, device-bound handle, not the key: store it in the keychain
let restored = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: blob)
```

- The private key never leaves the Secure Enclave; the blob only works on this device.
- Operations on a key with biometric or passcode flags (`signature(for:)`, `decapsulate`) prompt and block: call them from a `@concurrent` function or a dedicated actor, as with `SecItem*` (`keychain.md`). Pass an `LAContext` with `authenticationContext:` to reuse one authentication.
- Secure Enclave supports P-256 and, from 26, ML-KEM and ML-DSA (`quantum-secure.md`). Not Curve25519.
- Not in every Simulator or on every Mac: check `SecureEnclave.isAvailable`.

## Storing CryptoKit keys

- `SymmetricKey`, Curve25519 keys and Secure Enclave blobs: store their raw or data representation as a generic password item (`keychain.md`).
- Software ML-KEM, ML-DSA and X-Wing keys: store `integrityCheckedRepresentation` as a generic password and reload with `init(integrityCheckedRepresentation:)`. Secure Enclave ML-KEM and ML-DSA keys: `dataRepresentation`, as with P-256.
- P-256/P-384/P-521 keys: store as `SecKey` (`kSecClassKey`) from `x963Representation` with `SecKeyCreateWithData`, or as a generic password.
- See Apple's "Storing CryptoKit Keys in the Keychain".
