import XCTest
@testable import OpenFlowCore

final class ChunkedTranscriptionTests: XCTestCase {
    private let rate = 100   // tiny sample rate keeps the tests fast; the maths is the same at 16 kHz

    func testShortTakeIsOneRequestWithTheOriginalBytes() async throws {
        let wav = WAVEncoder.encode(samples: [Int16](repeating: 500, count: 300), sampleRate: rate)
        var calls: [Data] = []
        let text = try await ChunkedTranscription.transcribe(wav: wav, sampleRate: rate, maxChunkSeconds: 10) { part, duration, index, count in
            calls.append(part)
            XCTAssertEqual(duration, 3, accuracy: 0.001)
            XCTAssertEqual(index, 1); XCTAssertEqual(count, 1)
            return " one "
        }
        XCTAssertEqual(calls, [wav])
        XCTAssertEqual(text, " one ")
    }

    func testLongTakeIsSplitAtTheQuietestPointAndCoversEverySample() {
        // 25 s of loud audio with a silent gap at 8.0–8.3 s; limit 10 s, search the last 5 s.
        var samples = [Int16](repeating: 9000, count: 25 * rate)
        for i in 800..<830 { samples[i] = 0 }
        let parts = ChunkedTranscription.ranges(samples: samples, sampleRate: rate, maxChunkSeconds: 10, searchSeconds: 5)
        XCTAssertGreaterThanOrEqual(parts.count, 3)
        XCTAssertEqual(parts.first?.lowerBound, 0)
        XCTAssertEqual(parts.last?.upperBound, samples.count)
        for (a, b) in zip(parts, parts.dropFirst()) { XCTAssertEqual(a.upperBound, b.lowerBound) }
        for part in parts { XCTAssertLessThanOrEqual(part.count, 10 * rate) }
        XCTAssertTrue((800...830).contains(parts[0].upperBound), "cut \(parts[0].upperBound) should land in the silence")
    }

    func testPartsAreTranscribedInOrderAndJoined() async throws {
        let samples = [Int16](repeating: 1000, count: 25 * rate)
        let wav = WAVEncoder.encode(samples: samples, sampleRate: rate)
        var seen: [Int] = []
        var total = 0.0
        let text = try await ChunkedTranscription.transcribe(wav: wav, sampleRate: rate, maxChunkSeconds: 10) { part, duration, index, count in
            seen.append(index)
            total += duration
            XCTAssertLessThanOrEqual(part.count, 44 + 10 * self.rate * 2)
            XCTAssertEqual(ChunkedTranscription.samples(fromWAV: part)?.count, Int((duration * Double(self.rate)).rounded()))
            return index == 2 ? "  " : "part \(index) of \(count)"
        }
        XCTAssertEqual(seen, [1, 2, 3])
        XCTAssertEqual(total, 25, accuracy: 0.01)
        XCTAssertEqual(text, "part 1 of 3 part 3 of 3")
    }

    func testAFailingPartFailsTheWholeTakeSoItCanBeRetried() async {
        let wav = WAVEncoder.encode(samples: [Int16](repeating: 1, count: 25 * rate), sampleRate: rate)
        do {
            _ = try await ChunkedTranscription.transcribe(wav: wav, sampleRate: rate, maxChunkSeconds: 10) { _, _, index, _ in
                if index == 2 { throw ProviderError.http(status: 413, message: "too large") }
                return "ok"
            }
            XCTFail("expected error")
        } catch { XCTAssertEqual(error as? ProviderError, .http(status: 413, message: "too large")) }
    }

    func testWAVRoundTripAndTwentyMinuteTakeFitsUploadLimit() {
        let samples: [Int16] = [0, 1, -1, .max, .min, 1234]
        XCTAssertEqual(ChunkedTranscription.samples(fromWAV: WAVEncoder.encode(samples: samples, sampleRate: 16_000)), samples)
        XCTAssertNil(ChunkedTranscription.samples(fromWAV: Data("not a wav".utf8)))
        let partBytes = 44 + Int(ChunkedTranscription.maxChunkSeconds) * 16_000 * 2
        XCTAssertLessThan(partBytes, 25 * 1024 * 1024 - 64 * 1024, "each part must fit a 25 MB upload")
        let fullTake = 44 + Int(RecordingLimits.maxDuration) * 16_000 * 2
        XCTAssertGreaterThan(fullTake, 25 * 1024 * 1024, "a full 20-minute take would not fit in one request")
    }
}
