/// Owns only the current recording. At Stop, transfer its storage to inference;
/// do not retain a second full recording in the keyboard controller.
struct KeyboardRecordingBuffer {
    let maximumSampleCount: Int
    private(set) var samples: [Float] = []

    var count: Int { samples.count }
    var isFull: Bool { count == maximumSampleCount }

    mutating func begin() {
        reset()
        // Reserve once so repeated packet appends do not grow by doubling.
        samples.reserveCapacity(maximumSampleCount)
    }

    mutating func append(_ packet: [Float]) {
        let remaining = max(0, maximumSampleCount - count)
        samples.append(contentsOf: packet.prefix(remaining))
    }

    mutating func take() -> [Float] {
        let recording = samples
        samples = []
        return recording
    }

    mutating func reset() {
        samples = []
    }
}
