import AVFoundation

/// Mixes timestamped ScreenCaptureKit audio on the same serial queue as the video writer.
final class RecordingAudio {
    private static let rate: Int32 = 48_000
    private static let block = 480
    private static let holdback = 24 * block
    private let channels: Int
    private let microphoneMono: Bool
    private var converters: [Int: AVAudioConverter] = [:]
    private var pending: [Int: [Float]] = [:]
    private var written = 0
    private var received = 0

    init(mono: Bool, includesSystemAudio: Bool = false) {
        microphoneMono = mono
        channels = mono && !includesSystemAudio ? 1 : 2
    }

    func mixChannels(left: Float, right: Float, source: Int) -> (Float, Float) {
        guard source == 1, microphoneMono else { return (left, right) }
        let average = (left + right) * 0.5
        return (average, average)
    }

    var writerSettings: [String: Any] {
        [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: Self.rate,
         AVNumberOfChannelsKey: channels, AVEncoderBitRateKey: 128_000]
    }

    func receive(_ sample: CMSampleBuffer, source: Int, at time: CMTime) throws {
        guard let description = sample.formatDescription,
              sample.numSamples > 0 else { throw Self.error }
        let inputFormat = AVAudioFormat(cmAudioFormatDescription: description)
        guard let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(sample.numSamples)),
              inputFormat.sampleRate > 0 else { throw Self.error }
        input.frameLength = input.frameCapacity
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(sample.numSamples),
                                                          into: input.mutableAudioBufferList) == noErr else { throw Self.error }
        // Keep the capture channel count until after conversion. The mono path averages L and R.
        let count = min(inputFormat.channelCount, 2)
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(Self.rate),
                                         channels: count, interleaved: false) else { throw Self.error }
        let output: AVAudioPCMBuffer
        if inputFormat == target {
            output = input
        } else {
            let converter: AVAudioConverter
            if let existing = converters[source], existing.inputFormat == inputFormat {
                converter = existing
            } else {
                guard let created = AVAudioConverter(from: inputFormat, to: target) else { throw Self.error }
                created.primeMethod = .none
                converters[source] = created
                converter = created
            }
            let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * target.sampleRate / inputFormat.sampleRate)) + 32
            guard let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { throw Self.error }
            var supplied = false
            var error: NSError?
            let status = converter.convert(to: converted, error: &error) { _, state in
                state.pointee = supplied ? .noDataNow : .haveData
                defer { supplied = true }
                return supplied ? nil : input
            }
            guard status != .error else { throw error ?? Self.error }
            output = converted
        }
        guard let data = output.floatChannelData else { throw Self.error }
        let first = Int(CMTimeConvertScale(time, timescale: Self.rate, method: .roundHalfAwayFromZero).value)
        let end = first + Int(output.frameLength)
        var position = max(0, written, first)
        guard position < end else { return }
        received = max(received, end)
        while position < end {
            let blockIndex = position / Self.block
            let limit = min(end, (blockIndex + 1) * Self.block)
            var values = pending.removeValue(forKey: blockIndex) ?? [Float](repeating: 0, count: Self.block * channels)
            for frame in position..<limit {
                let inputIndex = frame - first
                let index = frame % Self.block * channels
                let (left, right) = mixChannels(left: data[0][inputIndex], right: data[Int(count) - 1][inputIndex],
                                                source: source)
                values[index] += channels == 1 ? (left + right) * 0.5 : left
                if channels == 2 { values[index + 1] += right }
            }
            pending[blockIndex] = values
            position = limit
        }
    }

    @discardableResult
    func drain(to input: AVAssetWriterInput, origin: CMTime, through end: CMTime, final: Bool = false) throws -> Bool {
        let videoEnd = Int(CMTimeConvertScale(end, timescale: Self.rate, method: .roundTowardZero).value)
        // Allow delayed startup packets to arrive before committing silence.
        // If a source never sends data, keep the audio track within one second
        // of video so backpressure from the missing input cannot stall encoding.
        let available = max(received - Self.holdback, videoEnd - Int(Self.rate))
        let limit = final ? videoEnd : min(videoEnd, available)
        while written < limit, input.isReadyForMoreMediaData {
            let offset = written % Self.block
            let count = min(Self.block - offset, limit - written)
            guard final || count == Self.block - offset else { break }
            let key = written / Self.block
            let values = pending[key] ?? [Float](repeating: 0, count: Self.block * channels)
            let samples = values[(offset * channels)..<((offset + count) * channels)].map { min(1, max(-1, $0)) }
            let pts = origin + CMTime(value: Int64(written), timescale: Self.rate)
            guard input.append(try Self.sample(samples, channels: channels, pts: pts)) else { throw Self.error }
            written += count
            if written % Self.block == 0 { pending.removeValue(forKey: key) }
        }
        return written >= limit
    }

    func discard(after end: CMTime) {
        let cutoff = max(written, Int(CMTimeConvertScale(end, timescale: Self.rate, method: .roundTowardZero).value))
        pending = pending.filter { $0.key <= cutoff / Self.block }
        let key = cutoff / Self.block
        if var values = pending[key] {
            for index in (cutoff % Self.block * channels)..<values.count { values[index] = 0 }
            pending[key] = values
        }
        received = min(received, cutoff)
        converters.removeAll()
    }

    static func sample(_ values: [Float], channels: Int, pts: CMTime) throws -> CMSampleBuffer {
        guard !values.isEmpty else { throw error }
        let size = values.count * MemoryLayout<Float>.size
        var description = AudioStreamBasicDescription(mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: UInt32(channels * 4),
            mFramesPerPacket: 1, mBytesPerFrame: UInt32(channels * 4), mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32, mReserved: 0)
        var format: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &description,
            layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format) == noErr,
            let format else { throw error }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: size,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: size,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block else { throw error }
        let copied = values.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                                                           offsetIntoDestination: 0, dataLength: size) }
        guard copied == noErr else { throw error }
        var sample: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault, dataBuffer: block,
            formatDescription: format, sampleCount: values.count / channels, presentationTimeStamp: pts,
            packetDescriptions: nil, sampleBufferOut: &sample) == noErr, let sample else { throw error }
        return sample
    }

    private static var error: WinShotError { .message("Could not mix recording audio.") }
}
