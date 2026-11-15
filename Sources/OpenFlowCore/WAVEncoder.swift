import Foundation

/// Encodes 16-bit little-endian PCM samples as a RIFF/WAVE file in memory.
public enum WAVEncoder {
    public static func encode(samples: [Int16], sampleRate: Int, channels: Int = 1) -> Data {
        let bytesPerSample = 2
        let dataSize = samples.count * bytesPerSample
        var data = Data(capacity: 44 + dataSize)
        func u32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + dataSize))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(UInt16(channels))
        u32(UInt32(sampleRate)); u32(UInt32(sampleRate * channels * bytesPerSample))
        u16(UInt16(channels * bytesPerSample)); u16(16)
        data.append(contentsOf: Array("data".utf8)); u32(UInt32(dataSize))
        samples.withUnsafeBufferPointer { buffer in
            for sample in buffer { var le = sample.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
        }
        return data
    }

    public static func duration(sampleCount: Int, sampleRate: Int) -> TimeInterval {
        sampleRate > 0 ? TimeInterval(sampleCount) / TimeInterval(sampleRate) : 0
    }
}
