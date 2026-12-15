import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

/// Captures audio from Rekordbox (or the whole Mac) with a Core Audio process tap,
/// measures peak levels, keeps recent samples for the spectrum analyzer
/// and optionally writes a 24-bit WAV file.
final class CaptureEngine {
    struct Config {
        /// Process objects to capture. nil = all sound of the Mac.
        var includeOnly: [AudioObjectID]?
        /// Device to tap a specific output stream of. nil = stereo mixdown of everything.
        var tapDeviceUID: String?
        var stream: Int = 0
        /// First channel (inside the stream) of the stereo pair to record.
        var channelOffset: Int = 0
        /// Device used as the clock of the capture.
        var clockDeviceUID: String?
    }

    struct Snapshot {
        var peakL: Float = 0
        var peakR: Float = 0
        var clipped = false
        var framesWritten: Int64 = 0
        var writeError: String?
    }

    private let ioQueue = DispatchQueue(label: "djsetrecorder.capture", qos: .userInteractive)
    private(set) var sampleRate: Double = 48_000

    private var tapID = unknownObject
    private var aggregateID = unknownObject
    private var procID: AudioDeviceIOProcID?

    // Owned by ioQueue
    private var tapChannels = 2
    private var channelOffset = 0
    private var file: AVAudioFile?
    private var buffer: AVAudioPCMBuffer?

    // Shared between threads, protected by lock
    private let lock = NSLock()
    private var shared = Snapshot()
    private var gain: Float = 1
    // Real incoming sample rate, measured against the host clock.
    private var measureStartNanos: UInt64 = 0
    private var measureFrames: Int64 = 0
    private var measuredRate: Double?
    // Current recording (main thread)
    private var recordingURL: URL?
    private var recordingFileRate: Double = 0
    static let ringSize = 16_384   // power of two
    private let ring: UnsafeMutablePointer<Float>
    private var ringIndex = 0

    init() {
        ring = .allocate(capacity: Self.ringSize)
        ring.initialize(repeating: 0, count: Self.ringSize)
    }

    deinit {
        stop()
        ring.deallocate()
    }

    // MARK: Capture

    func start(_ config: Config) throws {
        stop()
        lock.lock()
        measureStartNanos = 0
        measureFrames = 0
        measuredRate = nil
        lock.unlock()
        do {
            try startUnchecked(config)
        } catch {
            stop()
            throw error
        }
    }

    private func startUnchecked(_ config: Config) throws {
        let description: CATapDescription
        switch (config.includeOnly, config.tapDeviceUID) {
        case let (processes?, uid?):
            description = CATapDescription(processes: processes, deviceUID: uid, stream: UInt(config.stream))
        case let (processes?, nil):
            description = CATapDescription(stereoMixdownOfProcesses: processes)
        case let (nil, uid?):
            description = CATapDescription(excludingProcesses: [], deviceUID: uid, stream: UInt(config.stream))
        case (nil, nil):
            description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        }
        description.name = "DJ Set Recorder"
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var newTap = unknownObject
        try caCheck(AudioHardwareCreateProcessTap(description, &newTap),
                    "Could not connect to the audio. Check the permission in System Settings → Privacy & Security → Screen & System Audio Recording")
        tapID = newTap

        let format = try CA.value(tapID, kAudioTapPropertyFormat, initial: AudioStreamBasicDescription())
        guard format.mSampleRate > 0, format.mChannelsPerFrame > 0 else {
            throw AudioError(message: "Could not detect the audio format")
        }
        let channels = Int(format.mChannelsPerFrame)
        let offset = min(config.channelOffset, max(0, channels - 2))

        let tapList: [[String: Any]] = [[
            kAudioSubTapDriftCompensationKey: true,
            kAudioSubTapUIDKey: description.uuid.uuidString,
        ]]
        var aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "DJ Set Recorder",
            kAudioAggregateDeviceUIDKey: "DJSetRecorder-\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: tapList,
        ]
        if let clock = config.tapDeviceUID ?? config.clockDeviceUID, !clock.isEmpty {
            let subDevices: [[String: Any]] = [[kAudioSubDeviceUIDKey: clock]]
            aggregate[kAudioAggregateDeviceMainSubDeviceKey] = clock
            aggregate[kAudioAggregateDeviceSubDeviceListKey] = subDevices
        }

        var newAggregate = unknownObject
        try caCheck(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &newAggregate),
                    "Could not create the capture device")
        aggregateID = newAggregate

        // Audio arrives at the capture device's clock rate, which can differ from the
        // tap's own format (e.g. tap 48 kHz, controller 44.1 kHz). Using the wrong one
        // makes the recording play back pitched up or down.
        sampleRate = Self.deviceSampleRate(aggregateID) ?? format.mSampleRate

        guard let pcmFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2),
              let pcmBuffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: 16_384) else {
            throw AudioError(message: "Could not prepare the audio buffer")
        }
        ioQueue.sync {
            tapChannels = channels
            channelOffset = offset
            buffer = pcmBuffer
        }

        var newProc: AudioDeviceIOProcID?
        try caCheck(AudioDeviceCreateIOProcIDWithBlock(&newProc, aggregateID, ioQueue) { [weak self] _, input, _, _, _ in
            self?.process(input)
        }, "Could not start audio capture")
        procID = newProc
        try caCheck(AudioDeviceStart(aggregateID, procID), "Could not start audio capture")
    }

    /// Sample rate of the input stream the IOProc actually receives.
    private static func deviceSampleRate(_ device: AudioObjectID) -> Double? {
        let streams = CA.objectList(device, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
        if let last = streams.last,
           let asbd = try? CA.value(last, kAudioStreamPropertyVirtualFormat, initial: AudioStreamBasicDescription()),
           asbd.mSampleRate > 0 {
            return asbd.mSampleRate
        }
        if let rate = try? CA.value(device, kAudioDevicePropertyNominalSampleRate, initial: Float64(0)), rate > 0 {
            return rate
        }
        return nil
    }

    func stop() {
        if let procID, aggregateID != unknownObject {
            _ = AudioDeviceStop(aggregateID, procID)
            _ = AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        if aggregateID != unknownObject {
            _ = AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = unknownObject
        }
        if tapID != unknownObject {
            _ = AudioHardwareDestroyProcessTap(tapID)
            tapID = unknownObject
        }
    }

    /// The sample rate the audio really arrives at (falls back to the reported one).
    var effectiveSampleRate: Double {
        lock.lock(); defer { lock.unlock() }
        return measuredRate ?? sampleRate
    }

    private static let standardRates: [Double] = [22_050, 32_000, 44_100, 48_000, 88_200, 96_000, 176_400, 192_000]

    private static func snapRate(_ rate: Double) -> Double {
        let nearest = standardRates.min { abs($0 - rate) < abs($1 - rate) } ?? rate
        return abs(nearest - rate) / nearest < 0.02 ? nearest : rate.rounded()
    }

    // MARK: Recording

    func startRecording(to url: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let newFile = try AVAudioFile(forWriting: url, settings: settings,
                                      commonFormat: .pcmFormatFloat32, interleaved: false)
        lock.lock()
        shared.framesWritten = 0
        shared.writeError = nil
        shared.clipped = false
        lock.unlock()
        ioQueue.sync { file = newFile }
        recordingURL = url
        recordingFileRate = sampleRate
    }

    /// Closing the file (releasing it) finalizes the WAV header. If the audio really
    /// arrived at a different rate than the file was created with, the header is
    /// corrected so the recording plays at the right speed and pitch.
    func stopRecording() {
        ioQueue.sync { file = nil }
        guard let url = recordingURL else { return }
        recordingURL = nil
        let real = effectiveSampleRate
        if abs(real - recordingFileRate) / recordingFileRate > 0.005 {
            try? Self.patchWAVSampleRate(url, rate: UInt32(real))
        }
    }

    static func patchWAVSampleRate(_ url: URL, rate: UInt32) throws {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: 12)   // skip "RIFF" <size> "WAVE"
        while true {
            guard let header = try handle.read(upToCount: 8), header.count == 8 else { return }
            let id = String(decoding: header.prefix(4), as: UTF8.self)
            let size = UInt32(littleEndian: header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) })
            let dataStart = try handle.offset()
            if id == "fmt " {
                guard let fmt = try handle.read(upToCount: 16), fmt.count == 16 else { return }
                let blockAlign = UInt16(littleEndian: fmt.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12, as: UInt16.self) })
                var newRate = rate.littleEndian
                var byteRate = (rate * UInt32(blockAlign)).littleEndian
                try handle.seek(toOffset: dataStart + 4)
                try handle.write(contentsOf: Data(bytes: &newRate, count: 4))
                try handle.write(contentsOf: Data(bytes: &byteRate, count: 4))
                return
            }
            try handle.seek(toOffset: dataStart + UInt64(size) + UInt64(size & 1))
        }
    }

    // MARK: Levels & samples

    func takeSnapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        let snapshot = shared
        shared.peakL = 0
        shared.peakR = 0
        return snapshot
    }

    /// Copies the most recent `count` mono samples (oldest first).
    func copyLatestSamples(into destination: UnsafeMutablePointer<Float>, count: Int) {
        let n = min(count, Self.ringSize)
        lock.lock()
        defer { lock.unlock() }
        var index = (ringIndex - n + Self.ringSize) & (Self.ringSize - 1)
        for i in 0..<n {
            destination[i] = ring[index]
            index = (index + 1) & (Self.ringSize - 1)
        }
    }

    func clearSamples() {
        lock.lock()
        ring.update(repeating: 0, count: Self.ringSize)
        lock.unlock()
    }

    func resetClip() {
        lock.lock(); shared.clipped = false; lock.unlock()
    }

    func setGain(_ value: Float) {
        lock.lock(); gain = value; lock.unlock()
    }

    // MARK: Audio thread

    private struct ChannelPointer {
        let pointer: UnsafeMutablePointer<Float>
        let stride: Int
        let frames: Int
    }

    private func locate(_ list: UnsafeMutableAudioBufferListPointer, channel: Int) -> ChannelPointer? {
        var base = 0
        for audioBuffer in list {
            let count = Int(audioBuffer.mNumberChannels)
            if channel < base + count {
                guard count > 0, let data = audioBuffer.mData else { return nil }
                let frames = Int(audioBuffer.mDataByteSize) / (MemoryLayout<Float>.size * count)
                let pointer = data.assumingMemoryBound(to: Float.self).advanced(by: channel - base)
                return ChannelPointer(pointer: pointer, stride: count, frames: frames)
            }
            base += count
        }
        return nil
    }

    private func process(_ input: UnsafePointer<AudioBufferList>) {
        guard var buf = buffer else { return }
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        var total = 0
        for audioBuffer in list { total += Int(audioBuffer.mNumberChannels) }
        guard total > 0 else { return }

        // The tap's channels are the last ones of the capture device's input.
        let first = min(max(0, total - tapChannels) + channelOffset, total - 1)
        let second = min(first + 1, total - 1)
        guard let left = locate(list, channel: first),
              let right = locate(list, channel: second) else { return }
        let frames = min(left.frames, right.frames)
        guard frames > 0 else { return }

        if frames > Int(buf.frameCapacity) {
            guard let bigger = AVAudioPCMBuffer(pcmFormat: buf.format, frameCapacity: AVAudioFrameCount(frames)) else { return }
            buf = bigger
            buffer = bigger
        }
        guard let out = buf.floatChannelData else { return }

        lock.lock()
        let g = gain
        lock.unlock()

        let outL = out[0]
        let outR = out[1]
        var peakL: Float = 0
        var peakR: Float = 0
        for i in 0..<frames {
            let l = left.pointer[i * left.stride] * g
            let r = right.pointer[i * right.stride] * g
            outL[i] = l
            outR[i] = r
            peakL = max(peakL, abs(l))
            peakR = max(peakR, abs(r))
        }
        buf.frameLength = AVAudioFrameCount(frames)

        var written: Int64 = 0
        var writeError: String?
        if let file {
            do {
                try file.write(from: buf)
                written = Int64(frames)
            } catch {
                writeError = error.localizedDescription
                self.file = nil
            }
        }

        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        // Measure the real rate: skip the first 0.5 s (start-up bursts), then count frames.
        if measureStartNanos == 0 {
            measureStartNanos = now + 500_000_000
            measureFrames = 0
        } else if now >= measureStartNanos {
            measureFrames += Int64(frames)
            let seconds = Double(now - measureStartNanos) / 1e9
            if seconds >= 2 {
                measuredRate = Self.snapRate(Double(measureFrames) / seconds)
            }
        }
        shared.peakL = max(shared.peakL, peakL)
        shared.peakR = max(shared.peakR, peakR)
        if peakL >= 0.999 || peakR >= 0.999 { shared.clipped = true }
        shared.framesWritten += written
        if let writeError { shared.writeError = writeError }
        let mask = Self.ringSize - 1
        var index = ringIndex
        for i in 0..<frames {
            ring[index] = 0.5 * (outL[i] + outR[i])
            index = (index + 1) & mask
        }
        ringIndex = index
        lock.unlock()
    }
}
