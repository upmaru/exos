// Independent exos-seal/1 implementation on Apple CryptoKit (macOS 26 or later).
//
//   swift integration/seal_vectors.swift generate > test/fixtures/exos-seal-v1.json
//   swift integration/seal_vectors.swift open <seed> <context> <envelope>
//
// The seed is base64url. Only ever pass a disposable test key.
//
// OTP cannot load an ML-KEM key from its seed, so the fixture also holds the
// expanded key as `mlkem_decapsulation_key`. Take the first 64 bytes of
// SHAKE256(seed), wrap them as a seed-form ML-KEM-768 PKCS#8 key and copy `dk`
// from `openssl pkey -text`. The ExUnit test checks that it matches the public key.
import CryptoKit
import Foundation

extension Data {
    init?(base64url text: String) {
        var s = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        s += String(repeating: "=", count: (4 - s.count % 4) % 4)
        self.init(base64Encoded: s)
    }
    var base64url: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

let version = "exos-seal/1"

func key(_ secret: SymmetricKey, _ context: String) -> SymmetricKey {
    HKDF<SHA256>.deriveKey(
        inputKeyMaterial: secret, salt: Data(),
        info: Data(version.utf8) + [0] + Data(context.utf8), outputByteCount: 32)
}

func seal(_ plaintext: Data, to recipient: XWingMLKEM768X25519.PublicKey, _ context: String) throws -> String {
    let result = try recipient.encapsulate()
    let box = try AES.GCM.seal(
        plaintext, using: key(result.sharedSecret, context), authenticating: Data(context.utf8))
    let parts = [result.encapsulated, Data(box.nonce), box.ciphertext + box.tag]
    return ([version] + parts.map(\.base64url)).joined(separator: ".")
}

func open(_ envelope: String, with reader: XWingMLKEM768X25519.PrivateKey, _ context: String) throws -> Data {
    let parts = envelope.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
    guard parts.count == 4, parts[0] == version, let encapsulation = Data(base64url: parts[1]),
        let nonce = Data(base64url: parts[2]), let sealed = Data(base64url: parts[3])
    else { throw CocoaError(.coderInvalidValue) }
    let box = try AES.GCM.SealedBox(
        nonce: .init(data: nonce), ciphertext: sealed.dropLast(16), tag: sealed.suffix(16))
    let secret = try reader.decapsulate(encapsulation)
    return try AES.GCM.open(box, using: key(secret, context), authenticating: Data(context.utf8))
}

let args = CommandLine.arguments
switch args.dropFirst().first {
case "generate":
    let reader = try XWingMLKEM768X25519.PrivateKey.generate()
    let context = "journal/exos-test/019b4a5e-0000-7000-8000-000000000001"
    let plaintext = Data("exit 1\n\u{0}\u{e9}".utf8)
    let document: [String: String] = [
        "note": "Synthetic test key made by CryptoKit. Never provision it.",
        "seed": reader.seedRepresentation.base64url,
        "public_key": reader.publicKey.rawRepresentation.base64url,
        "context": context,
        "plaintext": plaintext.base64url,
        "envelope": try seal(plaintext, to: reader.publicKey, context),
    ]
    let options: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    print(String(decoding: try JSONSerialization.data(withJSONObject: document, options: options), as: UTF8.self))
case "open" where args.count == 5:
    let reader = try XWingMLKEM768X25519.PrivateKey(
        seedRepresentation: Data(base64url: args[2])!, publicKey: nil)
    FileHandle.standardOutput.write(try open(args[4], with: reader, args[3]))
default:
    FileHandle.standardError.write(Data("usage: generate | open <seed> <context> <envelope>\n".utf8))
    exit(2)
}
