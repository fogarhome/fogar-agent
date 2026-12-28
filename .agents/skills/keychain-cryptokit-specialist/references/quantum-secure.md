# Quantum-secure cryptography

**SDK Version:** `MLKEM768`, `MLKEM1024`, `XWingMLKEM768X25519`, `MLDSA65`, `MLDSA87`, HPKE ciphersuite `.XWingMLKEM768X25519_SHA256_AES_GCM_256`, and Secure Enclave ML-KEM/ML-DSA keys: iOS, iPadOS, Mac Catalyst, macOS, tvOS, visionOS, watchOS 26. `MLKEM768.OneTimePrivateKey`, `MLKEM1024.OneTimePrivateKey`, `XWingMLKEM768X25519.OneTimePrivateKey`, `KEMOneTimePrivateKey`: 27. `KEM` and `KEM.EncapsulationResult`: iOS 17, macOS 14, tvOS 17, watchOS 10, visionOS 1.

Data encrypted today can be stored and decrypted later by a quantum computer ("harvest now, decrypt later"). For new protocols and long-lived secrets, use **hybrid** schemes that stay secure if either the classical or the post-quantum algorithm is broken.

## Encrypt to a public key: HPKE with X-Wing

```swift
import CryptoKit

let recipientKey = try XWingMLKEM768X25519.PrivateKey()
let info = Data("com.example.messages v1".utf8)

var sender = try HPKE.Sender(recipientKey: recipientKey.publicKey,
                             ciphersuite: .XWingMLKEM768X25519_SHA256_AES_GCM_256, info: info)
let ciphertext = try sender.seal(message, authenticating: metadata)
let encapsulatedKey = sender.encapsulatedKey          // send with the ciphertext

var recipient = try HPKE.Recipient(privateKey: recipientKey,
                                   ciphersuite: .XWingMLKEM768X25519_SHA256_AES_GCM_256,
                                   info: info, encapsulatedKey: encapsulatedKey)
let plaintext = try recipient.open(ciphertext, authenticating: metadata)
```

## Key encapsulation (ML-KEM)

- Long-lived key: `try MLKEM768.PrivateKey()`, or in the Secure Enclave `try SecureEnclave.MLKEM768.PrivateKey(accessControl: access)` with an explicit `SecAccessControl` (the default is `AfterFirstUnlockThisDeviceOnly` with no flags); `try publicKey.encapsulate()` returns a `KEM.EncapsulationResult` (`sharedSecret`, `encapsulated`); `privateKey.decapsulate(_:)` recovers the shared secret. Derive keys from it with HKDF.
- **One-time keys (27)**: for ephemeral exchanges, `MLKEM768.OneTimePrivateKey()` (also `MLKEM1024` and `XWingMLKEM768X25519`) is faster; `decapsulate` consumes it, so the compiler rejects a second use. One-time keys can't be saved or loaded, and the Secure Enclave doesn't support them. Gate with `#available(iOS 27, macOS 27, *)` (and the other platforms you ship).

## Signatures (ML-DSA)

- `try MLDSA65.PrivateKey()` / `try MLDSA87.PrivateKey()` (or Secure Enclave variants with an explicit access control): `try privateKey.signature(for:)` (throws; optional `context:` overload), `publicKey.isValidSignature(_:for:)` (optional `context:` overload).
- **Hybrid signatures**: sign with both ML-DSA and an elliptic-curve key, send both, and accept only if both verify. Define the encoding (lengths, order) in your protocol.

## Rules

- Both sides must support the scheme: version your protocol and negotiate; keep the classical path for older peers until they upgrade.
- ML-KEM and ML-DSA keys and signatures are much larger than elliptic-curve ones: check message and storage size limits.
- Standard TLS through `URLSession` and Network framework is handled by the system; you don't need CryptoKit for transport security.
