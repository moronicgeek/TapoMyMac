import XCTest
@testable import TapoMyMac

final class GoveeDiscoveryTests: XCTestCase {
    func testScanUsesRespondingAddressAndRecognizesDeviceAcrossAddressChanges() throws {
        let packet = Data(#"{"msg":{"cmd":"scan","data":{"ip":"192.0.2.9","device":"AA:BB","sku":"H612A"}}}"#.utf8)
        let first = try XCTUnwrap(DiscoveredStrip(packet: packet, sender: "192.0.2.10"))
        let later = try XCTUnwrap(DiscoveredStrip(packet: packet, sender: "192.0.2.11"))
        XCTAssertEqual(first.model, "H612A")
        XCTAssertEqual(first.host, "192.0.2.10")
        XCTAssertEqual(first.id, later.id)
        XCTAssertEqual(later.host, "192.0.2.11")
    }

    func testScanIgnoresUnrelatedAndIncompletePackets() {
        for packet in [
            #"{"msg":{"cmd":"devStatus","data":{"device":"AA:BB","sku":"H612A"}}}"#,
            #"{"msg":{"cmd":"scan","data":{"account_topic":"reserve"}}}"#,
            #"{"msg":{"cmd":"scan","data":{"device":"","sku":"H612A"}}}"#,
            "invalid",
        ] {
            XCTAssertNil(DiscoveredStrip(packet: Data(packet.utf8), sender: "192.0.2.10"))
        }
    }
}
