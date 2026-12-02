import CryptoKit
import Foundation
import XCTest
@testable import TapoMyMac

final class PhonePairingTests: XCTestCase {
    func testPairingUsesSharedProofAndAuthenticatedFrame() throws {
        let code = "23456ABCDEFGHJKLMNPQ"
        let challenge = Data(0..<32)
        let proof = Data(HMAC<SHA256>.authenticationCode(for: challenge, using: PhonePairing.key("proof", code: code)))
        XCTAssertEqual(proof.map { String(format: "%02x", $0) }.joined(),
                       "720ce937507de5460bd5e38cf2b513cbde69f3927dc31fefda25060d15dd50b7")
        let payload = Data("fixture".utf8)
        let frame = try XCTUnwrap(PhonePairing.frame(for: payload, code: code, challenge: challenge, proof: proof))
        let size = frame.prefix(4).reduce(0) { ($0 << 8) + Int($1) }
        XCTAssertEqual(size, payload.count + 28)
        let box = try AES.GCM.SealedBox(combined: frame.dropFirst(4))
        let decoded = try AES.GCM.open(box, using: PhonePairing.key("configuration", code: code), authenticating: challenge)
        XCTAssertEqual(decoded, payload)
        XCTAssertNil(try PhonePairing.frame(for: payload, code: code, challenge: Data(repeating: 0, count: 32), proof: proof))
    }
}
