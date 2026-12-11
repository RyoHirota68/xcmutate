import CryptoKit
import Foundation
import Testing
@testable import MutatorRunner

/// The SHA-256 that the tool uses where CryptoKit does not exist (Linux) gives CryptoKit's digests.
@Suite("SHA-256 without CryptoKit")
struct PortableSHA256Tests {
    @Test func digestsEqualCryptoKit() {
        var inputs: [Data] = [Data(), Data("abc".utf8), Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)]
        inputs += [55, 56, 63, 64, 65, 127, 128, 1000].map { Data((0..<$0).map { UInt8($0 % 251) }) }
        for input in inputs {
            #expect(PortableSHA256.hash(data: input) == Array(CryptoKit.SHA256.hash(data: input)), "length \(input.count)")
        }
        // FIPS 180-4's example
        #expect(PortableSHA256.hash(data: Data("abc".utf8)).map { String(format: "%02x", $0) }.joined() == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test func updatesInPiecesEqualOneHash() {
        let data = Data((0..<1000).map { UInt8($0 % 256) })
        var hasher = PortableSHA256()
        for piece in stride(from: 0, to: data.count, by: 37) { hasher.update(data: data[piece..<min(piece + 37, data.count)]) }
        #expect(hasher.finalize() == PortableSHA256.hash(data: data))
    }
}
