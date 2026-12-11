import XCTest

final class KeyboardRecordingBufferTests: XCTestCase {
    func testRecordingContinuesBeyondFourteenSecondsAndKeepsFinalPacket() {
        let rate = 16_000
        var buffer = KeyboardRecordingBuffer(maximumSampleCount: 20 * rate)
        buffer.begin()
        for _ in 0..<16 { buffer.append([Float](repeating: 0.25, count: rate)) }
        XCTAssertEqual(buffer.count, 16 * rate)
        XCTAssertFalse(buffer.isFull)
        // Samples delivered during Stop's final flush must reach inference too.
        buffer.append([0.5, 0.75, 1])
        let recording = buffer.take()
        XCTAssertEqual(recording.count, 16 * rate + 3)
        XCTAssertEqual(Array(recording.suffix(3)), [0.5, 0.75, 1])
        XCTAssertEqual(buffer.count, 0)
    }

    func testCapCrossingPacketPreservesPrefixAndNeverGrowsPastLimit() {
        var buffer = KeyboardRecordingBuffer(maximumSampleCount: 5)
        buffer.begin()
        buffer.append([1, 2, 3])
        buffer.append([4, 5, 6, 7])
        XCTAssertTrue(buffer.isFull)
        buffer.append([8, 9])
        XCTAssertEqual(buffer.take(), [1, 2, 3, 4, 5])
        XCTAssertFalse(buffer.isFull)
    }

    func testCancellationAndNextRecordingDoNotRetainPreviousAudio() {
        var buffer = KeyboardRecordingBuffer(maximumSampleCount: 10)
        buffer.begin()
        buffer.append([1, 2, 3])
        buffer.reset()
        XCTAssertEqual(buffer.count, 0)
        buffer.begin()
        buffer.append([4, 5])
        XCTAssertEqual(buffer.take(), [4, 5])
        XCTAssertTrue(buffer.take().isEmpty)
    }
}
