import CoreAudio
import Foundation

/// An audio device as Core Audio reports it.
struct AudioDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let inputChannels: Int
    let outputChannels: Int
    let transportType: UInt32
}

struct CoreAudioError: LocalizedError {
    let status: OSStatus
    let operation: String

    var errorDescription: String? {
        "\(operation) falhou (código \(status))."
    }
}

func check(_ status: OSStatus, _ operation: String) throws {
    guard status == noErr else { throw CoreAudioError(status: status, operation: operation) }
}

/// Thin helpers over the Core Audio HAL property API.
enum AudioSystem {
    static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    static func allDevices() -> [AudioDevice] {
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else {
            return []
        }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return ids.compactMap { id in
            guard let uid = string(id, kAudioDevicePropertyDeviceUID) else { return nil }
            return AudioDevice(
                id: id,
                uid: uid,
                name: string(id, kAudioObjectPropertyName) ?? "Dispositivo \(id)",
                inputChannels: channelCount(id, scope: kAudioObjectPropertyScopeInput),
                outputChannels: channelCount(id, scope: kAudioObjectPropertyScopeOutput),
                transportType: uint32(id, kAudioDevicePropertyTransportType) ?? 0
            )
        }
    }

    static func defaultDevice(input: Bool) -> AudioDeviceID? {
        var addr = address(input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return status == noErr && id != kAudioObjectUnknown ? id : nil
    }

    static func channelCount(_ id: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, list) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(list).reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    static func uint32(
        _ id: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> UInt32? {
        var addr = address(selector, scope: scope)
        guard AudioObjectHasProperty(id, &addr) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    static func nominalSampleRate(_ id: AudioDeviceID) -> Double? {
        var addr = address(kAudioDevicePropertyNominalSampleRate)
        var value: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, value > 0 else { return nil }
        return value
    }

    /// Asks the device for a given I/O buffer size, clamped to what it supports. Returns the size in effect.
    @discardableResult
    static func setBufferFrameSize(_ id: AudioDeviceID, _ frames: UInt32) -> UInt32 {
        var requested = frames
        var rangeAddr = address(kAudioDevicePropertyBufferFrameSizeRange)
        var range = AudioValueRange()
        var rangeSize = UInt32(MemoryLayout<AudioValueRange>.size)
        if AudioObjectGetPropertyData(id, &rangeAddr, 0, nil, &rangeSize, &range) == noErr {
            requested = UInt32(min(max(Double(frames), range.mMinimum), range.mMaximum))
        }
        var addr = address(kAudioDevicePropertyBufferFrameSize)
        _ = AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &requested)
        return uint32(id, kAudioDevicePropertyBufferFrameSize) ?? requested
    }

    /// Hardware latency in frames for one direction: device latency + safety offset + first stream latency.
    static func hardwareLatency(_ id: AudioDeviceID, input: Bool) -> UInt32 {
        let scope = input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
        let device = uint32(id, kAudioDevicePropertyLatency, scope: scope) ?? 0
        let safety = uint32(id, kAudioDevicePropertySafetyOffset, scope: scope) ?? 0
        var stream: UInt32 = 0
        var addr = address(kAudioDevicePropertyStreams, scope: scope)
        var streamID = AudioStreamID(0)
        var size = UInt32(MemoryLayout<AudioStreamID>.size)
        if AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &streamID) == noErr, streamID != 0 {
            stream = uint32(streamID, kAudioStreamPropertyLatency) ?? 0
        }
        return device + safety + stream
    }

    /// True when the output currently plays through the Mac's built-in speakers (feedback risk with a nearby mic).
    static func isBuiltInSpeaker(_ id: AudioDeviceID) -> Bool {
        guard uint32(id, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeBuiltIn else { return false }
        let speakers: UInt32 = 0x6973_706B // 'ispk'
        let source = uint32(id, kAudioDevicePropertyDataSource, scope: kAudioObjectPropertyScopeOutput)
        // Devices without a data source (rare for built-in output) are treated as speakers to stay on the safe side.
        return source == nil || source == speakers
    }
}
