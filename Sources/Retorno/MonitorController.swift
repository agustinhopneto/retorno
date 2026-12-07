import AppKit
import AVFoundation
import CoreAudio
import Observation
import ServiceManagement

/// App state: device lists, user settings, and the monitoring engine.
@MainActor @Observable
final class MonitorController {
    static let bufferSizes = [16, 32, 64, 128, 256, 512]
    static let maxVolume = 1.5

    private(set) var inputDevices: [AudioDevice] = []
    private(set) var outputDevices: [AudioDevice] = []
    private(set) var isRunning = false
    private(set) var session: MonitorSession?
    private(set) var errorMessage: String?
    private(set) var microphoneDenied = false
    private(set) var speakerWarning = false
    private(set) var dropouts = 0

    /// Meter values, 0...1 on a -60...0 dBFS scale.
    private(set) var levelLeft: Float = 0
    private(set) var levelRight: Float = 0
    private(set) var clipping = false

    /// nil means "use the system default input".
    var inputUID: String? {
        didSet {
            guard inputUID != oldValue else { return }
            defaults.set(inputUID, forKey: Keys.input)
            if case .single(let index) = channelMode, index >= currentInputChannels { channelMode = .stereo }
            restartIfRunning()
        }
    }

    /// nil means "use the system default output".
    var outputUID: String? {
        didSet {
            guard outputUID != oldValue else { return }
            defaults.set(outputUID, forKey: Keys.output)
            restartIfRunning()
        }
    }

    var channelMode: ChannelMode {
        didSet {
            engine.setChannelMode(channelMode)
            defaults.set(channelMode.code, forKey: Keys.channelMode)
        }
    }

    /// Slider position, 0...maxVolume. Gain is volume squared, so the slider feels even across its range.
    var volume: Double {
        didSet {
            applyGain()
            defaults.set(volume, forKey: Keys.volume)
        }
    }

    var muted = false {
        didSet { applyGain() }
    }

    var bufferFrames: Int {
        didSet {
            guard bufferFrames != oldValue else { return }
            defaults.set(bufferFrames, forKey: Keys.bufferFrames)
            restartIfRunning()
        }
    }

    private(set) var launchAtLogin: Bool

    private let engine = MonitorEngine()
    private let defaults = UserDefaults.standard
    private var meterTimer: Timer?
    private var meterTicks = 0
    private var clipHoldTicks = 0
    private var runningInputID: AudioDeviceID?
    private var systemListeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var rateListener: (AudioDeviceID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)?

    private enum Keys {
        static let input = "inputUID"
        static let output = "outputUID"
        static let channelMode = "channelMode"
        static let volume = "volume"
        static let bufferFrames = "bufferFrames"
        static let wasRunning = "wasRunning"
    }

    init() {
        inputUID = defaults.string(forKey: Keys.input)
        outputUID = defaults.string(forKey: Keys.output)
        channelMode = ChannelMode(code: defaults.object(forKey: Keys.channelMode) as? Int ?? ChannelMode.stereo.code)
        volume = defaults.object(forKey: Keys.volume) as? Double ?? 1
        let savedBuffer = defaults.integer(forKey: Keys.bufferFrames)
        bufferFrames = Self.bufferSizes.contains(savedBuffer) ? savedBuffer : 128
        launchAtLogin = SMAppService.mainApp.status == .enabled

        refreshDevices()
        listenToSystem()
        if defaults.bool(forKey: Keys.wasRunning) { start() }
    }

    // MARK: Derived state

    var selectedInput: AudioDevice? {
        let id = resolvedInputID
        return inputDevices.first { $0.id == id }
    }

    var currentInputChannels: Int { selectedInput?.inputChannels ?? 0 }

    var channelOptions: [ChannelMode] {
        let channels = currentInputChannels
        guard channels > 1 else { return [] }
        return [.stereo, .mix] + (0..<channels).map { .single($0) }
    }

    var gain: Float { muted ? 0 : Float(volume * volume) }

    private var resolvedInputID: AudioDeviceID? {
        if let uid = inputUID, let device = inputDevices.first(where: { $0.uid == uid }) { return device.id }
        return AudioSystem.defaultDevice(input: true)
    }

    private var resolvedOutputID: AudioDeviceID? {
        if let uid = outputUID, let device = outputDevices.first(where: { $0.uid == uid }) { return device.id }
        return AudioSystem.defaultDevice(input: false)
    }

    // MARK: Actions

    func toggle() {
        isRunning ? stop() : start()
    }

    func start() {
        errorMessage = nil
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            microphoneDenied = false
            startEngine()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                Task { @MainActor in
                    if granted {
                        self.microphoneDenied = false
                        self.startEngine()
                    } else {
                        self.microphoneWasDenied()
                    }
                }
            }
        default:
            microphoneWasDenied()
        }
    }

    func stop() {
        stopEngine()
        defaults.set(false, forKey: Keys.wasRunning)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            errorMessage = "Não deu para mudar a abertura automática: \(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Engine

    private func startEngine() {
        guard let inID = resolvedInputID else {
            fail("Nenhuma entrada de áudio encontrada.")
            return
        }
        guard let outID = resolvedOutputID else {
            fail("Nenhuma saída de áudio encontrada.")
            return
        }
        do {
            session = try engine.start(MonitorConfiguration(
                inputDevice: inID,
                outputDevice: outID,
                bufferFrames: UInt32(bufferFrames),
                channelMode: channelMode,
                gain: gain
            ))
            isRunning = true
            dropouts = 0
            runningInputID = inID
            defaults.set(true, forKey: Keys.wasRunning)
            watchSampleRate(of: inID)
            updateSpeakerWarning()
            startMeter()
        } catch {
            fail(error.localizedDescription)
        }
    }

    private func stopEngine() {
        engine.stop()
        isRunning = false
        session = nil
        runningInputID = nil
        unwatchSampleRate()
        stopMeter()
    }

    private func restartIfRunning() {
        if isRunning { startEngine() }
    }

    private func fail(_ message: String) {
        stopEngine()
        errorMessage = message
    }

    private func microphoneWasDenied() {
        stopEngine()
        microphoneDenied = true
        errorMessage = "O Retorno não tem permissão para usar o microfone."
    }

    private func applyGain() {
        engine.setGain(gain)
    }

    // MARK: Devices

    private func refreshDevices() {
        let all = AudioSystem.allDevices().sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        inputDevices = all.filter { $0.inputChannels > 0 }
        outputDevices = all.filter { $0.outputChannels > 0 }
    }

    private func devicesChanged() {
        refreshDevices()
        guard isRunning else { return }
        if let running = runningInputID, !inputDevices.contains(where: { $0.id == running }) {
            if inputUID == nil {
                startEngine()
            } else {
                fail("A entrada foi desconectada.")
            }
            return
        }
        // Output gone or changed: restart on whatever output now resolves (falls back to the system default).
        startEngine()
    }

    private func listenToSystem() {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let selectors: [(AudioObjectPropertySelector, @MainActor () -> Void)] = [
            (kAudioHardwarePropertyDevices, { [weak self] in self?.devicesChanged() }),
            (kAudioHardwarePropertyDefaultInputDevice, { [weak self] in
                guard let self, self.inputUID == nil else { return }
                self.restartIfRunning()
            }),
            (kAudioHardwarePropertyDefaultOutputDevice, { [weak self] in
                guard let self, self.outputUID == nil else { return }
                self.restartIfRunning()
            })
        ]
        for (selector, action) in selectors {
            var address = AudioSystem.address(selector)
            let block: AudioObjectPropertyListenerBlock = { _, _ in
                MainActor.assumeIsolated { action() }
            }
            if AudioObjectAddPropertyListenerBlock(system, &address, .main, block) == noErr {
                systemListeners.append((address, block))
            }
        }
    }

    private func watchSampleRate(of device: AudioDeviceID) {
        unwatchSampleRate()
        var address = AudioSystem.address(kAudioDevicePropertyNominalSampleRate)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated { self?.restartIfRunning() }
        }
        if AudioObjectAddPropertyListenerBlock(device, &address, .main, block) == noErr {
            rateListener = (device, address, block)
        }
    }

    private func unwatchSampleRate() {
        guard var listener = rateListener else { return }
        AudioObjectRemovePropertyListenerBlock(listener.0, &listener.1, .main, listener.2)
        rateListener = nil
    }

    private func updateSpeakerWarning() {
        guard isRunning, let output = resolvedOutputID else {
            speakerWarning = false
            return
        }
        let inputIsBuiltIn = selectedInput?.transportType == kAudioDeviceTransportTypeBuiltIn
        speakerWarning = inputIsBuiltIn && AudioSystem.isBuiltInSpeaker(output)
    }

    // MARK: Meter

    private func startMeter() {
        stopMeter()
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickMeter() }
        }
        RunLoop.main.add(timer, forMode: .common)
        meterTimer = timer
    }

    private func stopMeter() {
        meterTimer?.invalidate()
        meterTimer = nil
        levelLeft = 0
        levelRight = 0
        clipping = false
    }

    private func tickMeter() {
        let peaks = engine.takePeaks()
        levelLeft = max(Self.meterValue(peaks.left), levelLeft - 0.025)
        levelRight = max(Self.meterValue(peaks.right), levelRight - 0.025)
        if max(peaks.left, peaks.right) >= 0.99 {
            clipHoldTicks = 45
        } else if clipHoldTicks > 0 {
            clipHoldTicks -= 1
        }
        clipping = clipHoldTicks > 0

        meterTicks += 1
        if meterTicks % 30 == 0 {
            dropouts += engine.takeDropouts()
            updateSpeakerWarning()
        }
    }

    private static func meterValue(_ peak: Float) -> Float {
        guard peak > 0 else { return 0 }
        let decibels = 20 * log10(peak)
        return min(max((decibels + 60) / 60, 0), 1)
    }
}
