import AVFoundation
import Foundation

/// Records microphone audio and produces 16 kHz mono WAV data for whisper.
final class AudioRecorder: NSObject {
    private let engine = AVAudioEngine()
    private var floatBuffers: [AVAudioPCMBuffer] = []
    private var sourceFormat: AVAudioFormat?
    private(set) var isRecording = false
    /// RMS level 0...1 for UI feedback
    var onLevel: ((Float) -> Void)?

    enum RecError: LocalizedError {
        case unavailable
        var errorDescription: String? { "Microphone unavailable. Check System Settings → Privacy → Microphone." }
    }

    func start() throws {
        floatBuffers = []
        let input = engine.inputNode
        sourceFormat = input.outputFormat(forBus: 0)
        guard let sf = sourceFormat, sf.channelCount > 0 else { throw RecError.unavailable }

        input.installTap(onBus: 0, bufferSize: 4096, format: sourceFormat) { [weak self] buffer, _ in
            guard let self else { return }
            self.floatBuffers.append(buffer)
            if let ch = buffer.floatChannelData?.pointee {
                var sum: Float = 0
                let n = Int(buffer.frameLength)
                if n > 0 {
                    for i in 0..<n { sum += ch[i] * ch[i] }
                    let rms = sqrt(sum / Float(n))
                    let level = min(1, rms * 12)
                    DispatchQueue.main.async { self.onLevel?(level) }
                }
            }
        }
        engine.prepare()
        try engine.start()
        isRecording = true
    }

    /// Stop recording and return 16 kHz mono Int16 WAV data.
    func stop() -> Data? {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        isRecording = false
        defer { onLevel?(0) }
        guard let src = sourceFormat, !floatBuffers.isEmpty else { return nil }

        // Concatenate captured buffers
        let totalFrames = floatBuffers.reduce(0) { $0 + Int($1.frameLength) }
        guard totalFrames > 0,
              let merged = AVAudioPCMBuffer(pcmFormat: src, frameCapacity: AVAudioFrameCount(totalFrames)) else { return nil }
        merged.frameLength = AVAudioFrameCount(totalFrames)
        var offset: AVAudioFramePosition = 0
        for buf in floatBuffers {
            if let dst = merged.floatChannelData, let srcCh = buf.floatChannelData {
                let frames = AVAudioFrameCount(buf.frameLength)
                for ch in 0..<Int(src.channelCount) {
                    memcpy(dst[ch].advanced(by: Int(offset)), srcCh[ch], Int(frames) * MemoryLayout<Float>.size)
                }
            }
            offset += AVAudioFramePosition(buf.frameLength)
        }

        // Convert to 16 kHz mono
        guard let dstFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: src, to: dstFormat) else { return nil }
        let ratio = 16000.0 / src.sampleRate
        let outFrames = AVAudioFrameCount(Double(totalFrames) * ratio) + 16
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: outFrames) else { return nil }

        var supplied = false
        var error: NSError?
        converter.convert(to: outBuffer, error: &error) { _, outStatus in
            if supplied { outStatus.pointee = .noDataNow; return nil }
            supplied = true
            outStatus.pointee = .haveData
            return merged
        }
        guard error == nil, outBuffer.frameLength > 0 else { return nil }

        // Wrap PCM in a WAV header
        let pcm = Data(bytes: outBuffer.int16ChannelData![0], count: Int(outBuffer.frameLength) * 2)
        return Self.wavHeader(pcmCount: pcm.count, sampleRate: 16000) + pcm
    }

    static func wavHeader(pcmCount: Int, sampleRate: Int) -> Data {
        var header = Data()
        func append(_ s: String) { header.append(s.data(using: .ascii)!) }
        func appendU32(_ v: UInt32) { var l = v.littleEndian; Data(bytes: &l, count: 4).withUnsafeBytes { header.append(contentsOf: $0) } }
        func appendU16(_ v: UInt16) { var l = v.littleEndian; Data(bytes: &l, count: 2).withUnsafeBytes { header.append(contentsOf: $0) } }
        append("RIFF"); appendU32(UInt32(36 + pcmCount)); append("WAVE")
        append("fmt "); appendU32(16); appendU16(1); appendU16(1)
        appendU32(UInt32(sampleRate)); appendU32(UInt32(sampleRate * 2)); appendU16(2); appendU16(16)
        append("data"); appendU32(UInt32(pcmCount))
        return header
    }
}