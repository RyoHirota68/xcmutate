#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
import Testing
@testable import MutatorRunner

/// The SHA-256 that the tool uses where CryptoKit does not exist (Linux) gives CryptoKit's digests. The comparison
/// with CryptoKit runs where CryptoKit exists (macOS); the published examples and the hash in pieces run everywhere.
@Suite("SHA-256 without CryptoKit")
struct PortableSHA256Tests {
    @Test func digestsEqualPublishedExamples() {
        let examples = [
            ("", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
            // FIPS 180-4's examples: one block, and a message that needs a second block for its length
            ("abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
            ("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq", "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"),
        ]
        for (message, digest) in examples {
            #expect(PortableSHA256.hash(data: Data(message.utf8)).map { String(format: "%02x", $0) }.joined() == digest, "\(message)")
        }
    }

    #if canImport(CryptoKit)
    @Test func digestsEqualCryptoKit() {
        var inputs: [Data] = [Data(), Data("abc".utf8), Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)]
        inputs += [55, 56, 63, 64, 65, 127, 128, 1000].map { Data((0..<$0).map { UInt8($0 % 251) }) }
        for input in inputs {
            #expect(PortableSHA256.hash(data: input) == Array(CryptoKit.SHA256.hash(data: input)), "length \(input.count)")
        }
    }
    #endif

    @Test func updatesInPiecesEqualOneHash() {
        let data = Data((0..<1000).map { UInt8($0 % 256) })
        var hasher = PortableSHA256()
        for piece in stride(from: 0, to: data.count, by: 37) { hasher.update(data: data[piece..<min(piece + 37, data.count)]) }
        #expect(hasher.finalize() == PortableSHA256.hash(data: data))
    }
}
