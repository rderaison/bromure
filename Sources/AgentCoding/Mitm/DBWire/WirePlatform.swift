import Foundation
#if canImport(CommonCrypto)
import CommonCrypto
#endif
#if canImport(Security)
import Security
#endif
#if canImport(_CryptoExtras)
import _CryptoExtras   // swift-crypto's PBKDF2 and RSA off Apple platforms
#endif

// What the database proxy needs from the platform, behind one function (or
// type) each: the protocol code reads the same on macOS and on Linux.

#if canImport(Security)
/// The certificate the proxy presents to a guest that asks for TLS: a
/// SecIdentity for SecureTransport. (Linux: its own type, for its TLS.)
typealias WireTLSIdentity = SecIdentity
#endif

/// PBKDF2-HMAC-SHA256, 32 bytes (SCRAM-SHA-256's SaltedPassword).
func wirePBKDF2SHA256(password: [UInt8], salt: Data, iterations: Int) throws -> Data {
#if canImport(CommonCrypto)
    var out = [UInt8](repeating: 0, count: 32)
    let rc = salt.withUnsafeBytes { s in
        CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                             password.map { Int8(bitPattern: $0) }, password.count,
                             s.bindMemory(to: UInt8.self).baseAddress, salt.count,
                             CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(iterations),
                             &out, out.count)
    }
    guard rc == kCCSuccess else { throw WireError.authFailed("PBKDF2 failed (\(rc))") }
    return Data(out)
#else
    do {
        let key = try KDF.Insecure.PBKDF2.deriveKey(from: password, salt: salt, using: .sha256,
                                                    outputByteCount: 32, unsafeUncheckedRounds: iterations)
        return key.withUnsafeBytes { Data($0) }
    } catch {
        throw WireError.authFailed("PBKDF2 failed (\(error))")
    }
#endif
}

/// RSA-OAEP (SHA-1) of `plaintext` under a public key given as DER, a
/// SubjectPublicKeyInfo or a bare PKCS#1 RSAPublicKey (MySQL's full
/// authentication without TLS).
func wireRSAOAEPSHA1Encrypt(publicKeyDER der: Data, _ plaintext: Data) throws -> Data {
#if canImport(Security)
    // SubjectPublicKeyInfo → strip the header so Security gets PKCS#1.
    let pkcs1 = MySQLWire.pkcs1FromSPKI(der) ?? der
    let attrs: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
    var cfErr: Unmanaged<CFError>?
    guard let key = SecKeyCreateWithData(pkcs1 as CFData, attrs as CFDictionary, &cfErr) else {
        throw WireError.authFailed("unusable server public key")
    }
    guard let enc = SecKeyCreateEncryptedData(key, .rsaEncryptionOAEPSHA1, plaintext as CFData, &cfErr) else {
        throw WireError.authFailed("RSA encryption failed")
    }
    return enc as Data
#else
    let key: _RSA.Encryption.PublicKey
    do { key = try _RSA.Encryption.PublicKey(unsafeDERRepresentation: der) } catch {
        throw WireError.authFailed("unusable server public key")
    }
    do { return try key.encrypt(plaintext, padding: .PKCS1_OAEP) } catch {
        throw WireError.authFailed("RSA encryption failed")
    }
#endif
}
