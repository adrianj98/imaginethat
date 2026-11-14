import SwiftUI

/// What the camera panel shows, worked out from one camera's status. Kept
/// apart from the view so it can be tested.
public struct CameraPanelModel {
    public let camera: CameraStatus

    public init(camera: CameraStatus) {
        self.camera = camera
    }

    public static let previewNotice = "Your Mac will leave the internet while it is on the camera's Wi-Fi."
    static let joinWiFiHint = "Join the camera's Wi-Fi to change this"

    public var batteryText: String { camera.battery < 0 ? "—" : "\(camera.battery)%" }

    public var freeText: String {
        camera.freeBytes < 0 ? "—" : ByteCountFormatter.string(fromByteCount: camera.freeBytes, countStyle: .file)
    }

    public func elapsedText(now: Date) -> String? {
        guard camera.recording, let since = camera.recordingSince else { return nil }
        let s = max(0, Int(now.timeIntervalSince(since)))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }

    /// A problem the camera itself reports, such as a preview that stopped.
    public var problemText: String? { camera.error.isEmpty ? nil : camera.error }

    public var recordTitle: String { camera.recording ? "Stop" : "Record" }
    /// Recording goes over Bluetooth, or the camera's Wi-Fi when joined.
    public var canRecord: Bool { camera.bluetooth || camera.wifi }
    public var recordHint: String? { canRecord ? nil : "Not connected" }

    /// The X5 takes photos only over Wi-Fi.
    public var canPhoto: Bool { camera.wifi }
    public var photoHint: String? { canPhoto ? nil : "Join the camera's Wi-Fi to take a photo" }

    public func settingHint(_ setting: CameraSetting) -> String? {
        setting.needsWiFi && !camera.wifi ? Self.joinWiFiHint : nil
    }

    /// The camera's Wi-Fi network name.
    public var wifiName: String { "\(camera.name).OSC" }

    public func message(for error: Error) -> String {
        guard let e = error as? SourceError else { return error.localizedDescription }
        switch e.code {
        case "wifi_not_joined": return "Join the Wi-Fi network named \(wifiName) on your Mac"
        case "no_route": return "Not connected"
        case "timeout": return "The camera did not answer."
        case "unreachable": return "The camera is out of reach."
        case "rejected": return "The camera refused that."
        case "bluetooth_off": return "Bluetooth control is off in Settings."
        case "busy": return "The camera is still answering the last press."
        default: return e.message
        }
    }
}

/// One camera's controls: shutter, status, settings and live preview.
struct CameraPanel: View {
    @ObservedObject var cameras: CameraBridge
    let id: String

    @State private var settings: [CameraSetting] = []
    @State private var message: String?
    @State private var busy = false
    @State private var previewAsked = false
    @State private var previewOn = false
    @State private var frame: NSImage?

    private var camera: CameraStatus? { cameras.cameras.first { $0.id == id } }

    var body: some View {
        if let camera {
            content(CameraPanelModel(camera: camera))
                .task(id: camera.wifi) { await loadSettings() }
                .onAppear { cameras.watchWiFi(true) }
                .onDisappear {
                    stopPreview()
                    cameras.watchWiFi(false)
                }
        } else {
            Text("This camera is out of reach.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func content(_ model: CameraPanelModel) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text(model.camera.name).font(.title2.bold())
                status(model)
                shutter(model)
                settingsSection(model)
                preview(model)
                if let problem = model.problemText {
                    Text(problem).foregroundStyle(.orange).font(.callout)
                }
                if let message {
                    Text(message).foregroundStyle(.red).font(.callout)
                }
            }
            .padding(24)
            .frame(maxWidth: 560, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func status(_ model: CameraPanelModel) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
            GridRow { Text("Battery").foregroundStyle(.secondary); Text(model.batteryText) }
            GridRow { Text("Free space").foregroundStyle(.secondary); Text(model.freeText) }
            GridRow {
                Text("Recording").foregroundStyle(.secondary)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(model.elapsedText(now: context.date) ?? "No")
                }
            }
            GridRow {
                Text("Connection").foregroundStyle(.secondary)
                Text([model.camera.bluetooth ? "Bluetooth" : nil, model.camera.wifi ? "Wi-Fi" : nil]
                    .compactMap { $0 }.joined(separator: " and ").nonEmpty ?? "None")
            }
            if !model.camera.lastFile.isEmpty {
                GridRow { Text("Last clip").foregroundStyle(.secondary); Text(model.camera.lastFile) }
            }
        }
    }

    private func shutter(_ model: CameraPanelModel) -> some View {
        HStack(spacing: 12) {
            Button(model.recordTitle) { act { try await cameras.shutter(id, model.camera.recording ? "stop" : "start") } }
                .buttonStyle(.borderedProminent)
                .tint(model.camera.recording ? .red : .accentColor)
                .disabled(!model.canRecord || busy)
                .help(model.recordHint ?? "")
            Button("Photo") { act { try await cameras.shutter(id, "photo") } }
                .disabled(!model.canPhoto || busy)
                .help(model.photoHint ?? "")
            if model.camera.bluetooth && !model.camera.wifi {
                Button("Turn On Camera Wi-Fi") { act { try await cameras.wifiOn(id) } }
                    .disabled(busy)
            }
        }
    }

    @ViewBuilder
    private func settingsSection(_ model: CameraPanelModel) -> some View {
        if !settings.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Settings").font(.headline)
                ForEach(settings) { setting in
                    Picker(setting.label, selection: Binding(
                        get: { setting.value },
                        set: { value in act { try await cameras.set(id, key: setting.key, value: value); await loadSettings() } }
                    )) {
                        ForEach(setting.choices ?? [setting.value], id: \.self) { Text($0.isEmpty ? "—" : $0).tag($0) }
                    }
                    .disabled(model.settingHint(setting) != nil || busy)
                    if let hint = model.settingHint(setting) {
                        Text(hint).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func preview(_ model: CameraPanelModel) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Live Preview").font(.headline)
            if previewOn {
                Group {
                    if let frame {
                        Image(nsImage: frame).resizable().aspectRatio(contentMode: .fit)
                    } else {
                        ProgressView().frame(maxWidth: .infinity, minHeight: 120)
                    }
                }
                .task { await pollFrames() }
                Button("Stop Preview") { stopPreview() }
            } else if previewAsked {
                Text(CameraPanelModel.previewNotice).font(.callout)
                HStack {
                    Button("Show Preview") { act { try await cameras.startPreview(id); previewOn = true } }
                    Button("Cancel") { previewAsked = false }
                }
            } else {
                Button("Live Preview…") { previewAsked = true }
            }
        }
    }

    private func pollFrames() async {
        while !Task.isCancelled && previewOn {
            if let data = cameras.previewFrame(id), let image = NSImage(data: data) { frame = image }
            try? await Task.sleep(nanoseconds: 100_000_000) // 10 frames a second
        }
    }

    private func stopPreview() {
        if previewOn { cameras.stopPreview(id) }
        previewOn = false
        previewAsked = false
        frame = nil
    }

    private func loadSettings() async {
        settings = (try? await cameras.settings(id)) ?? []
    }

    private func act(_ work: @escaping @MainActor () async throws -> Void) {
        guard let camera else { return }
        busy = true
        message = nil
        Task { @MainActor in
            defer { busy = false }
            do {
                try await work()
            } catch {
                message = CameraPanelModel(camera: camera).message(for: error)
            }
        }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
