import Foundation

enum WAVEncoder {
    static let outputSampleRate = 16_000

    static func encode(samples: [Float], inputSampleRate: Double) -> Data {
        let resampled = resample(samples: samples, from: inputSampleRate, to: Double(outputSampleRate))
        var pcm = Data(capacity: resampled.count * 2)

        for sample in resampled {
            let clamped = max(-1, min(1, sample))
            var value = Int16(clamped * Float(Int16.max)).littleEndian
            withUnsafeBytes(of: &value) { pcm.append(contentsOf: $0) }
        }

        var output = Data()
        output.appendASCII("RIFF")
        output.appendUInt32(UInt32(36 + pcm.count))
        output.appendASCII("WAVE")
        output.appendASCII("fmt ")
        output.appendUInt32(16)
        output.appendUInt16(1)
        output.appendUInt16(1)
        output.appendUInt32(UInt32(outputSampleRate))
        output.appendUInt32(UInt32(outputSampleRate * 2))
        output.appendUInt16(2)
        output.appendUInt16(16)
        output.appendASCII("data")
        output.appendUInt32(UInt32(pcm.count))
        output.append(pcm)
        return output
    }

    /// Linear interpolation with no band limiting, so downsampling here aliases. Every
    /// capture path already arrives at 16 kHz through `StreamingResampler`, which filters;
    /// this stays for the equal-rate passthrough and for callers that only need length.
    static func resample(samples: [Float], from inputRate: Double, to outputRate: Double) -> [Float] {
        guard !samples.isEmpty, inputRate > 0, outputRate > 0 else { return [] }
        guard abs(inputRate - outputRate) > 0.5 else { return samples }

        let outputCount = max(1, Int((Double(samples.count) * outputRate / inputRate).rounded()))
        let scale = inputRate / outputRate

        return (0..<outputCount).map { index in
            let sourcePosition = Double(index) * scale
            let lower = min(Int(sourcePosition), samples.count - 1)
            let upper = min(lower + 1, samples.count - 1)
            let fraction = Float(sourcePosition - Double(lower))
            return samples[lower] + (samples[upper] - samples[lower]) * fraction
        }
    }

    /// Decode a PCM16 RIFF/WAVE payload into mono Float samples (`-1.0 ... 1.0`),
    /// resampling to `targetSampleRate` (default 16 kHz) when required.
    static func decodePCM16Mono(wav: Data, targetSampleRate: Int = outputSampleRate) -> (samples: [Float], sampleRate: Int)? {
        guard wav.count >= 44 else { return nil }
        let bytes = [UInt8](wav)
        guard bytes[0...3].elementsEqual("RIFF".utf8),
              bytes[8...11].elementsEqual("WAVE".utf8) else {
            return nil
        }

        func readUInt16(_ offset: Int) -> UInt16 {
            UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
        }

        func readUInt32(_ offset: Int) -> UInt32 {
            UInt32(bytes[offset])
                | (UInt32(bytes[offset + 1]) << 8)
                | (UInt32(bytes[offset + 2]) << 16)
                | (UInt32(bytes[offset + 3]) << 24)
        }

        var audioFormat: UInt16 = 0
        var channels: Int = 0
        var sampleRate: Int = 0
        var bitsPerSample: Int = 0
        var dataRange: Range<Int>?

        var offset = 12
        while offset + 8 <= bytes.count {
            let chunkID = Array(bytes[offset..<(offset + 4)])
            let chunkSize = Int(readUInt32(offset + 4))
            let bodyStart = offset + 8
            guard chunkSize >= 0, bodyStart <= bytes.count else { break }
            let bodyEnd = min(bytes.count, bodyStart + chunkSize)

            if chunkID.elementsEqual("fmt ".utf8), bodyEnd - bodyStart >= 16 {
                audioFormat = readUInt16(bodyStart)
                channels = Int(readUInt16(bodyStart + 2))
                sampleRate = Int(readUInt32(bodyStart + 4))
                bitsPerSample = Int(readUInt16(bodyStart + 14))
            } else if chunkID.elementsEqual("data".utf8) {
                dataRange = bodyStart..<bodyEnd
            }

            let paddedSize = chunkSize + (chunkSize & 1)
            if offset + 8 + paddedSize <= offset { break }
            offset += 8 + paddedSize
        }

        guard audioFormat == 1,
              bitsPerSample == 16,
              (1...2).contains(channels),
              sampleRate > 0,
              let dataRange else {
            return nil
        }

        let bytesPerFrame = channels * 2
        let frameCount = dataRange.count / bytesPerFrame
        guard frameCount > 0 else { return ([], targetSampleRate) }

        var mono = [Float]()
        mono.reserveCapacity(frameCount)
        let scale: Float = 1.0 / Float(Int16.max)
        for frame in 0..<frameCount {
            let base = dataRange.lowerBound + frame * bytesPerFrame
            if channels == 1 {
                let sample = Int16(bitPattern: readUInt16(base))
                mono.append(Float(sample) * scale)
            } else {
                let left = Float(Int16(bitPattern: readUInt16(base))) * scale
                let right = Float(Int16(bitPattern: readUInt16(base + 2))) * scale
                mono.append((left + right) * 0.5)
            }
        }

        if targetSampleRate > 0 && abs(Double(sampleRate) - Double(targetSampleRate)) > 0.5 {
            return (resample(samples: mono, from: Double(sampleRate), to: Double(targetSampleRate)), targetSampleRate)
        }
        return (mono, sampleRate)
    }
}

private extension Data {
    mutating func appendASCII(_ string: String) {
        append(string.data(using: .ascii)!)
    }

    mutating func appendUInt16(_ value: UInt16) {
        var littleEndian = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndian) { append(contentsOf: $0) }
    }

    mutating func appendUInt32(_ value: UInt32) {
        var littleEndian = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndian) { append(contentsOf: $0) }
    }
}
