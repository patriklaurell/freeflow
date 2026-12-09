import Foundation
import XCTest

final class CapturePacketTests: XCTestCase {
    private let id = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!

    private func packet(sequence: Int = 0, bytes: [UInt8] = [0, 128, 0, 0, 255, 127]) -> [String: Any] {
        ["type": "audio", "sessionID": id.uuidString, "sequence": sequence,
         "sampleRate": 16_000, "sampleCount": bytes.count / 2,
         "data": Data(bytes).base64EncodedString()]
    }

    func testLittleEndianPCMIsNormalizedAndSequenced() throws {
        var stream = CapturePacketStream(sessionID: id)
        let samples = try XCTUnwrap(stream.consume(packet()))
        XCTAssertEqual(samples, [-1, 0, Float(32_767) / 32_768])
        XCTAssertEqual(stream.nextSequence, 1)
        XCTAssertEqual(stream.totalSamples, 3)
        XCTAssertThrowsError(try stream.consume(packet()))
    }

    func testStalePacketsAndFinalMessagesCannotAffectNewSession() throws {
        var stream = CapturePacketStream(sessionID: UUID())
        XCTAssertNil(try stream.consume(packet()))
        XCTAssertFalse(try stream.acceptFinal([
            "type": "stopped", "sessionID": id.uuidString, "nextSequence": 0, "totalSamples": 0
        ]))
        XCTAssertEqual(stream.totalSamples, 0)
    }

    func testStopRequiresEveryPacketAndMatchingSampleTotal() throws {
        var stream = CapturePacketStream(sessionID: id)
        let final: [String: Any] = [
            "type": "stopped", "sessionID": id.uuidString, "nextSequence": 2, "totalSamples": 6
        ]
        _ = try stream.consume(packet())
        XCTAssertThrowsError(try stream.acceptFinal(final))
        _ = try stream.consume(packet(sequence: 1))
        XCTAssertTrue(try stream.acceptFinal(final))
        var wrongCount = final
        wrongCount["totalSamples"] = 7
        XCTAssertThrowsError(try stream.acceptFinal(wrongCount))
    }

    func testCorruptPacketsDoNotAdvanceTheStream() {
        let corruptions: [(String, Any)] = [
            ("data", "not-base64"), ("data", "AA=="), ("sampleCount", 4_097),
            ("sampleCount", 0), ("sampleRate", 48_000), ("sequence", 2),
            ("sequence", 0.5), ("sequence", true), ("sampleCount", -1)
        ]
        for (key, value) in corruptions {
            var stream = CapturePacketStream(sessionID: id)
            var message = packet()
            message[key] = value
            XCTAssertThrowsError(try stream.consume(message), "Expected invalid \(key)")
            XCTAssertEqual(stream.nextSequence, 0)
            XCTAssertEqual(stream.totalSamples, 0)
        }
    }
}
