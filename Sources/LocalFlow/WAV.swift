import Foundation

let sampleRate = 16_000

func wav(_ samples: [Float]) -> Data {
    var data = Data()
    func append<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }

    let bytes = samples.count * 2
    data.append(contentsOf: "RIFF".utf8)
    append(UInt32(36 + bytes))
    data.append(contentsOf: "WAVEfmt ".utf8)
    append(UInt32(16))
    append(UInt16(1))
    append(UInt16(1))
    append(UInt32(sampleRate))
    append(UInt32(sampleRate * 2))
    append(UInt16(2))
    append(UInt16(16))
    data.append(contentsOf: "data".utf8)
    append(UInt32(bytes))
    for sample in samples {
        append(Int16((max(-1, min(1, sample)) * Float(Int16.max)).rounded()))
    }
    return data
}
