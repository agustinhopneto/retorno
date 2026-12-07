import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

/// Which input channels reach the headphones.
enum ChannelMode: Hashable {
    /// Channel 1 on the left, channel 2 on the right (a mono device plays on both sides).
    case stereo
    /// Every input channel averaged, on both sides.
    case mix
    /// One input channel (0-based), on both sides.
    case single(Int)

    var code: Int {
        switch self {
        case .stereo: -2
        case .mix: -1
        case .single(let index): index
        }
    }

    init(code: Int) {
        switch code {
        case -1: self = .mix
        case 0...: self = .single(code)
        default: self = .stereo
        }
    }
}

struct MonitorConfiguration {
    var inputDevice: AudioDeviceID
    var outputDevice: AudioDeviceID
    var bufferFrames: UInt32
    var channelMode: ChannelMode
    var gain: Float
}

struct MonitorSession {
    let sampleRate: Double
    let inputChannels: Int
    /// Estimated mic-to-ear latency in milliseconds.
    let latencyMilliseconds: Double
}

/// Plays one input device through one output device with two AUHAL units and a ring buffer in between.
/// Using Core Audio directly (instead of AVAudioEngine) keeps latency at a few milliseconds and lets the
/// input and output be different devices.
///
/// `start` and `stop` must be called from one thread (the main thread). Gain and channel mode can change
/// at any time; the audio threads read them atomically.
final class MonitorEngine: @unchecked Sendable {
    private static let maxFrames = 8192

    private var inputUnit: AudioUnit?
    private var outputUnit: AudioUnit?
    private var inputList: UnsafeMutableAudioBufferListPointer?
    private var inputChannels = 0

    private let ring = StereoRingBuffer(minimumFrames: 32_768)
    private let mixScratch = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames * 2)
    private let outputScratch = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames * 2)

    // Fixed while running; written by `start` before the units start.
    private var targetFill = 0
    private var maxFill = 0

    // Output thread only.
    private var currentGain: Float = 1
    private var primed = false

    private let channelModeCode = Atomic<Int>(ChannelMode.stereo.code)
    private let gainBits = Atomic<UInt32>(Float(1).bitPattern)
    private let peakLeftBits = Atomic<UInt32>(0)
    private let peakRightBits = Atomic<UInt32>(0)
    private let dropoutCount = Atomic<Int>(0)

    var isRunning: Bool { outputUnit != nil }

    deinit {
        stop()
        mixScratch.deallocate()
        outputScratch.deallocate()
    }

    // MARK: Controls (any thread)

    func setGain(_ gain: Float) {
        gainBits.store(max(0, gain).bitPattern, ordering: .relaxed)
    }

    func setChannelMode(_ mode: ChannelMode) {
        channelModeCode.store(mode.code, ordering: .relaxed)
    }

    /// Input peak levels (0...1+) since the last call.
    func takePeaks() -> (left: Float, right: Float) {
        (Float(bitPattern: peakLeftBits.exchange(0, ordering: .relaxed)),
         Float(bitPattern: peakRightBits.exchange(0, ordering: .relaxed)))
    }

    /// Number of times the output ran out of input audio since the last call.
    func takeDropouts() -> Int {
        dropoutCount.exchange(0, ordering: .relaxed)
    }

    // MARK: Lifecycle

    func start(_ config: MonitorConfiguration) throws -> MonitorSession {
        stop()

        let inID = config.inputDevice
        let outID = config.outputDevice
        guard let sampleRate = AudioSystem.nominalSampleRate(inID) else {
            throw CoreAudioError(status: kAudioHardwareBadDeviceError, operation: "Ler a taxa de amostragem da entrada")
        }
        let channels = min(AudioSystem.channelCount(inID, scope: kAudioObjectPropertyScopeInput), 64)
        guard channels > 0 else {
            throw CoreAudioError(status: kAudioHardwareBadDeviceError, operation: "Encontrar canais de entrada")
        }

        let inBuffer = AudioSystem.setBufferFrameSize(inID, config.bufferFrames)
        let outBuffer = inID == outID ? inBuffer : AudioSystem.setBufferFrameSize(outID, config.bufferFrames)
        let block = Int(max(inBuffer, outBuffer))
        targetFill = block
        maxFill = block * 3 + 64

        inputChannels = channels
        setChannelMode(config.channelMode)
        setGain(config.gain)
        currentGain = config.gain
        primed = false
        ring.reset()
        _ = takePeaks()
        _ = takeDropouts()

        let list = AudioBufferList.allocate(maximumBuffers: channels)
        for index in 0..<channels {
            list[index] = AudioBuffer(
                mNumberChannels: 1,
                mDataByteSize: UInt32(Self.maxFrames * MemoryLayout<Float>.size),
                mData: UnsafeMutableRawPointer(UnsafeMutablePointer<Float>.allocate(capacity: Self.maxFrames))
            )
        }
        inputList = list

        do {
            let refCon = Unmanaged.passUnretained(self).toOpaque()

            // Input: AUHAL with only its input side enabled, delivering Float32 at the device's own rate.
            let input = try Self.makeHAL()
            inputUnit = input
            var on: UInt32 = 1
            var off: UInt32 = 0
            try check(AudioUnitSetProperty(input, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, 4), "Ativar a entrada")
            try check(AudioUnitSetProperty(input, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &off, 4), "Configurar a entrada")
            var inDevice = inID
            try check(AudioUnitSetProperty(input, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                           &inDevice, UInt32(MemoryLayout<AudioDeviceID>.size)), "Escolher o dispositivo de entrada")
            var inFormat = Self.floatFormat(sampleRate: sampleRate, channels: channels)
            try check(AudioUnitSetProperty(input, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                                           &inFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "Definir o formato da entrada")
            var maxFrames = UInt32(Self.maxFrames)
            try check(AudioUnitSetProperty(input, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, 4), "Configurar a entrada")
            var inCallback = AURenderCallbackStruct(inputProc: inputCallback, inputProcRefCon: refCon)
            try check(AudioUnitSetProperty(input, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                           &inCallback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "Configurar a entrada")
            try check(AudioUnitInitialize(input), "Inicializar a entrada")

            // Output: AUHAL pulling stereo Float32 at the input's rate; it converts to the output device's rate.
            let output = try Self.makeHAL()
            outputUnit = output
            var outDevice = outID
            try check(AudioUnitSetProperty(output, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                           &outDevice, UInt32(MemoryLayout<AudioDeviceID>.size)), "Escolher o dispositivo de saída")
            var outFormat = Self.floatFormat(sampleRate: sampleRate, channels: 2)
            try check(AudioUnitSetProperty(output, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                           &outFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "Definir o formato da saída")
            try check(AudioUnitSetProperty(output, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, 4), "Configurar a saída")
            var outCallback = AURenderCallbackStruct(inputProc: outputCallback, inputProcRefCon: refCon)
            try check(AudioUnitSetProperty(output, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                           &outCallback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "Configurar a saída")
            try check(AudioUnitInitialize(output), "Inicializar a saída")

            try check(AudioOutputUnitStart(input), "Iniciar a entrada")
            try check(AudioOutputUnitStart(output), "Iniciar a saída")
        } catch {
            stop()
            throw error
        }

        let outRate = AudioSystem.nominalSampleRate(outID) ?? sampleRate
        let inFrames = Double(AudioSystem.hardwareLatency(inID, input: true) + inBuffer)
        let outFrames = Double(AudioSystem.hardwareLatency(outID, input: false) + outBuffer)
        let latency = (inFrames + Double(targetFill)) / sampleRate + outFrames / outRate
        return MonitorSession(sampleRate: sampleRate, inputChannels: channels, latencyMilliseconds: latency * 1000)
    }

    func stop() {
        for unit in [outputUnit, inputUnit].compactMap({ $0 }) {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }
        outputUnit = nil
        inputUnit = nil
        if let list = inputList {
            for buffer in list { buffer.mData?.deallocate() }
            free(list.unsafeMutablePointer)
            inputList = nil
        }
    }

    // MARK: Audio threads

    fileprivate func renderInput(
        flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        timeStamp: UnsafePointer<AudioTimeStamp>,
        frames: UInt32
    ) -> OSStatus {
        guard let unit = inputUnit, let list = inputList else { return noErr }
        let count = Int(frames)
        guard count <= Self.maxFrames else { return kAudioUnitErr_TooManyFramesToProcess }

        let channels = inputChannels
        for index in 0..<channels { list[index].mDataByteSize = frames * 4 }
        let status = AudioUnitRender(unit, flags, timeStamp, 1, frames, list.unsafeMutablePointer)
        guard status == noErr else { return status }

        let out = mixScratch
        var peakL: Float = 0
        var peakR: Float = 0
        let mode = channelModeCode.load(ordering: .relaxed)

        if mode == -1 {
            let scale = 1 / Float(channels)
            for frame in 0..<count {
                var sum: Float = 0
                for index in 0..<channels {
                    sum += list[index].mData!.assumingMemoryBound(to: Float.self)[frame]
                }
                let value = sum * scale
                out[frame * 2] = value
                out[frame * 2 + 1] = value
                peakL = max(peakL, abs(value))
            }
            peakR = peakL
        } else {
            let leftIndex = mode >= 0 ? min(mode, channels - 1) : 0
            let rightIndex = mode >= 0 ? leftIndex : min(1, channels - 1)
            let left = list[leftIndex].mData!.assumingMemoryBound(to: Float.self)
            let right = list[rightIndex].mData!.assumingMemoryBound(to: Float.self)
            for frame in 0..<count {
                let l = left[frame]
                let r = right[frame]
                out[frame * 2] = l
                out[frame * 2 + 1] = r
                peakL = max(peakL, abs(l))
                peakR = max(peakR, abs(r))
            }
        }

        ring.write(out, frames: count)
        storeMax(peakL, into: peakLeftBits)
        storeMax(peakR, into: peakRightBits)
        return noErr
    }

    fileprivate func renderOutput(frames: UInt32, data: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
        guard let data else { return noErr }
        let buffers = UnsafeMutableAudioBufferListPointer(data)
        let count = Int(frames)
        guard buffers.count >= 2, count <= Self.maxFrames,
              let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
              let right = buffers[1].mData?.assumingMemoryBound(to: Float.self)
        else { return noErr }

        let available = ring.availableFrames
        if !primed {
            // Wait for a small cushion before playing so the first reads don't run dry.
            guard available >= max(count, targetFill) else {
                left.update(repeating: 0, count: count)
                right.update(repeating: 0, count: count)
                return noErr
            }
            primed = true
        }
        if available > maxFill {
            // Input is running ahead (e.g. two devices with different clocks): drop audio to keep latency low.
            ring.skip(frames: available - targetFill)
        }

        let got = ring.read(into: outputScratch, frames: count)
        if got < count {
            (outputScratch + got * 2).update(repeating: 0, count: (count - got) * 2)
            primed = false
            dropoutCount.add(1, ordering: .relaxed)
        }

        // Ramp the gain over the buffer so volume changes and mute don't click.
        let target = Float(bitPattern: gainBits.load(ordering: .relaxed))
        var gain = currentGain
        let step = (target - gain) / Float(count)
        for frame in 0..<count {
            gain += step
            left[frame] = outputScratch[frame * 2] * gain
            right[frame] = outputScratch[frame * 2 + 1] * gain
        }
        currentGain = target
        return noErr
    }

    private func storeMax(_ value: Float, into atomic: borrowing Atomic<UInt32>) {
        if value > Float(bitPattern: atomic.load(ordering: .relaxed)) {
            atomic.store(value.bitPattern, ordering: .relaxed)
        }
    }

    // MARK: Helpers

    private static func makeHAL() throws -> AudioUnit {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw CoreAudioError(status: kAudioUnitErr_InvalidElement, operation: "Encontrar o AUHAL")
        }
        var unit: AudioUnit?
        try check(AudioComponentInstanceNew(component, &unit), "Criar a unidade de áudio")
        guard let unit else { throw CoreAudioError(status: -1, operation: "Criar a unidade de áudio") }
        return unit
    }

    private static func floatFormat(sampleRate: Double, channels: Int) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32,
            mReserved: 0
        )
    }
}

private let inputCallback: AURenderCallback = { refCon, flags, timeStamp, _, frames, _ in
    Unmanaged<MonitorEngine>.fromOpaque(refCon).takeUnretainedValue()
        .renderInput(flags: flags, timeStamp: timeStamp, frames: frames)
}

private let outputCallback: AURenderCallback = { refCon, _, _, _, frames, data in
    Unmanaged<MonitorEngine>.fromOpaque(refCon).takeUnretainedValue()
        .renderOutput(frames: frames, data: data)
}
