import SwiftUI

struct MonitorView: View {
    @Bindable var controller: MonitorController

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            notices
            Divider()
            settings
            Divider()
            footer
        }
        .padding(16)
        .frame(width: 330)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: controller.isRunning ? "ear.fill" : "ear")
                .font(.title2)
                .foregroundStyle(controller.isRunning ? Color.accentColor : .secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text("Retorno").font(.headline)
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer()
            Toggle("Monitorar", isOn: Binding(
                get: { controller.isRunning },
                set: { $0 ? controller.start() : controller.stop() }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
        }
    }

    private var statusText: String {
        guard controller.isRunning, let session = controller.session else { return "Desligado" }
        let rate = session.sampleRate / 1000
        let rateText = rate.rounded() == rate ? String(format: "%.0f", rate) : String(format: "%.1f", rate)
        return "Monitorando · ~\(Int(session.latencyMilliseconds.rounded())) ms · \(rateText) kHz"
    }

    // MARK: Notices

    @ViewBuilder
    private var notices: some View {
        if let error = controller.errorMessage {
            VStack(alignment: .leading, spacing: 6) {
                Label(error, systemImage: "xmark.octagon.fill")
                    .foregroundStyle(.red)
                if controller.microphoneDenied {
                    Button("Abrir ajustes de privacidade") { controller.openMicrophoneSettings() }
                        .controlSize(.small)
                }
            }
            .font(.callout)
        }
        if controller.speakerWarning {
            Label("Microfone e alto-falantes do Mac ao mesmo tempo dão microfonia. Use fones.",
                  systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
        }
        if controller.dropouts > 0 {
            Label("Ouvindo estalos? Aumente o buffer.", systemImage: "waveform.badge.exclamationmark")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Settings

    private var settings: some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 12) {
            GridRow {
                rowLabel("Entrada")
                Picker("Entrada", selection: $controller.inputUID) {
                    Text("Padrão do sistema").tag(String?.none)
                    Divider()
                    ForEach(controller.inputDevices) { device in
                        Text(device.name).tag(String?.some(device.uid))
                    }
                }
                .labelsHidden()
            }

            if !controller.channelOptions.isEmpty {
                GridRow {
                    rowLabel("Canais")
                    Picker("Canais", selection: $controller.channelMode) {
                        ForEach(controller.channelOptions, id: \.self) { mode in
                            Text(label(for: mode)).tag(mode)
                        }
                    }
                    .labelsHidden()
                }
            }

            GridRow {
                rowLabel("Saída")
                Picker("Saída", selection: $controller.outputUID) {
                    Text("Padrão do sistema").tag(String?.none)
                    Divider()
                    ForEach(controller.outputDevices) { device in
                        Text(device.name).tag(String?.some(device.uid))
                    }
                }
                .labelsHidden()
            }

            GridRow {
                rowLabel("Volume")
                HStack(spacing: 8) {
                    Button {
                        controller.muted.toggle()
                    } label: {
                        Image(systemName: controller.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .frame(width: 18)
                            .foregroundStyle(controller.muted ? .red : .primary)
                    }
                    .buttonStyle(.borderless)
                    .help(controller.muted ? "Ativar som" : "Silenciar")

                    Slider(value: $controller.volume, in: 0...MonitorController.maxVolume)
                        .disabled(controller.muted)

                    Text("\(Int((controller.volume * 100).rounded()))%")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 40, alignment: .trailing)
                }
            }

            GridRow {
                rowLabel("Nível")
                LevelMeter(
                    left: controller.levelLeft,
                    right: controller.levelRight,
                    clipping: controller.clipping
                )
            }

            GridRow {
                rowLabel("Buffer")
                VStack(alignment: .leading, spacing: 4) {
                    Picker("Buffer", selection: $controller.bufferFrames) {
                        ForEach(MonitorController.bufferSizes, id: \.self) { size in
                            Text("\(size)").tag(size)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    Text("Menor = menos atraso, mas mais risco de estalos.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func rowLabel(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .gridColumnAlignment(.trailing)
    }

    private func label(for mode: ChannelMode) -> String {
        switch mode {
        case .stereo: "Estéreo (1 e 2)"
        case .mix: "Mix de todos (mono)"
        case .single(let index): "Canal \(index + 1) (mono)"
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            Toggle("Abrir ao iniciar sessão", isOn: Binding(
                get: { controller.launchAtLogin },
                set: { controller.setLaunchAtLogin($0) }
            ))
            .toggleStyle(.checkbox)
            Spacer()
            Button("Sair") { NSApplication.shared.terminate(nil) }
                .keyboardShortcut("q")
        }
        .font(.callout)
    }
}

/// Two horizontal peak bars (left/right) on a -60...0 dBFS scale.
struct LevelMeter: View {
    let left: Float
    let right: Float
    let clipping: Bool

    var body: some View {
        HStack(spacing: 6) {
            VStack(spacing: 3) {
                bar(left)
                bar(right)
            }
            Circle()
                .fill(clipping ? Color.red : Color.secondary.opacity(0.25))
                .frame(width: 8, height: 8)
                .help("Acende quando a entrada satura")
        }
        .frame(height: 15)
    }

    private func bar(_ value: Float) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.18))
                Capsule()
                    .fill(LinearGradient(
                        stops: [
                            .init(color: .green, location: 0),
                            .init(color: .green, location: 0.7),
                            .init(color: .yellow, location: 0.85),
                            .init(color: .red, location: 1)
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    ))
                    .mask(alignment: .leading) {
                        Rectangle().frame(width: proxy.size.width * CGFloat(value))
                    }
            }
        }
        .frame(height: 6)
    }
}
