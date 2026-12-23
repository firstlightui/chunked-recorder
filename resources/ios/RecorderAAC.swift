import AVFoundation
import AudioToolbox

// ADTS has no file header to rewrite. Keep only this slice in memory while
// AudioFile continues writing at absolute offsets across the capture run.
private final class ADTSOutput {
    var offset: Int64 = 0
    var bytes = Data()

    static func from(_ pointer: UnsafeMutableRawPointer) -> ADTSOutput {
        Unmanaged<ADTSOutput>.fromOpaque(pointer).takeUnretainedValue()
    }
}

final class RecorderAAC {
    struct EncodingFailure: Error { let status: OSStatus }

    private let output = ADTSOutput()
    private var file: AudioFileID?
    private var encoder: ExtAudioFileRef?

    private func check(_ status: OSStatus) throws {
        if status != noErr { throw EncodingFailure(status: status) }
    }

    init(rate: Double) throws {
        var format = AudioStreamBasicDescription(mSampleRate: 44100, mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 1024, mBytesPerFrame: 0,
            mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        try check(AudioFileInitializeWithCallbacks(Unmanaged.passUnretained(output).toOpaque(), {
            _, _, _, _, read in
            read.pointee = 0
            return noErr
        }, { context, offset, count, buffer, written in
            let output = ADTSOutput.from(context)
            guard offset == output.offset else { return kAudioFilePositionError }
            output.bytes.append(buffer.assumingMemoryBound(to: UInt8.self), count: Int(count))
            output.offset += Int64(count)
            written.pointee = count
            return noErr
        }, { ADTSOutput.from($0).offset }, {
            ADTSOutput.from($0).offset == $1 ? noErr : kAudioFilePositionError
        }, kAudioFileAAC_ADTSType, &format, [], &file))
        try check(ExtAudioFileWrapAudioFileID(file!, true, &encoder))
        let pcm = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        try check(ExtAudioFileSetProperty(encoder!, kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size), pcm.streamDescription))
        var converter: AudioConverterRef?
        var size = UInt32(MemoryLayout<AudioConverterRef?>.size)
        try check(ExtAudioFileGetProperty(encoder!, kExtAudioFileProperty_AudioConverter, &size, &converter))
        var bitrate: UInt32 = 64000
        try check(AudioConverterSetProperty(converter!, kAudioConverterEncodeBitRate, 4, &bitrate))
        var config: UnsafeRawPointer?
        try check(ExtAudioFileSetProperty(encoder!, kExtAudioFileProperty_ConverterConfig, size, &config))
    }

    deinit {
        if let encoder { ExtAudioFileDispose(encoder) }
        if let file { AudioFileClose(file) }
    }

    func encode(_ samples: [Float], final: Bool) throws -> Data {
        guard let active = encoder else { throw EncodingFailure(status: kAudioFileNotOpenError) }
        try samples.withUnsafeBytes { raw in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1,
                mDataByteSize: UInt32(raw.count), mData: UnsafeMutableRawPointer(mutating: raw.baseAddress)))
            try check(ExtAudioFileWrite(active, UInt32(samples.count), &list))
        }
        if final { try drain() }
        guard !output.bytes.isEmpty else { throw EncodingFailure(status: kAudioFileInvalidPacketOffsetError) }
        defer { output.bytes = Data() }
        return output.bytes
    }

    @discardableResult func drain() throws -> Data {
        guard let active = encoder else { return Data() }
        encoder = nil
        try check(ExtAudioFileDispose(active))
        let closed = AudioFileClose(file!)
        file = nil
        try check(closed)
        return output.bytes
    }
}
