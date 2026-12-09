import AppKit
import SwiftUI

/// What the AI tab of the edit panel shows for the photo being edited.
@MainActor
final class AIEditSession: ObservableObject {
    @Published var instruction = ""
    @Published var quality: AIEditor.Quality = .standard
    /// Also tell the model to keep the photo true to the original. Remembered.
    @Published var realistic = UserDefaults.standard.object(forKey: "aiEditRealistic") as? Bool ?? true {
        didSet { UserDefaults.standard.set(realistic, forKey: "aiEditRealistic") }
    }
    @Published var isRunning = false
    @Published var progress: AIEditor.Progress?
    @Published var problem: String?
    /// The queue's id for the edit this panel is waiting for.
    var jobID: UUID?

    func reset() {
        jobID = nil
        instruction = ""
        isRunning = false
        progress = nil
        problem = nil
    }
}

/// The AI tab: asks before downloading the model, then takes an instruction.
struct AIEditSection: View {
    @ObservedObject var session: AIEditSession
    @ObservedObject var models: AIModelStore
    /// The size of the picture an edit would start from.
    let photoSize: CGSize?
    /// An AI edit is on screen and can be undone.
    let hasResult: Bool
    @ObservedObject var queue: AIEditQueue = .shared
    /// Whether a result can be saved beside this photo without the user.
    var canQueue = true
    let onEdit: () -> Void
    var onQueue: () -> Void = {}
    let onCancel: () -> Void
    let onUndo: () -> Void

    private var model: AIModel? { models.model(AIEditor.modelID) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeading(title: "Edit with AI")
            if !AIEditor.isIncluded {
                note("This build of ImageThat doesn't include AI editing.")
            } else if !AIEditor.hasEnoughMemory {
                note("AI editing needs a Mac with at least 16 GB of memory.")
            } else if let model {
                if model.installed { editor } else { consent(model) }
            } else {
                note("The AI model list couldn't be read.")
            }
        }
        .onAppear { models.refresh() }
    }

    // MARK: - Before the model is downloaded

    private func consent(_ model: AIModel) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(model.does).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                fact("lock.shield", "Runs on this Mac. Your photos are never sent anywhere.")
                fact("arrow.down.circle", "A \(model.bytes.asFileSize) download, kept in ~/.imagethat/models.")
                fact("network", "Comes from \(model.source), which will see this Mac's IP address.")
                fact("memorychip", "Uses about 6 GB of memory while editing.")
            }
            if let url = URL(string: model.licenseURL) {
                Link("\(model.name) · \(model.license) licence", destination: url)
                    .font(.system(size: 11))
            }
            if let download = models.download, download.modelID == model.id {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: download.fraction).tint(.white)
                    Text(download.checking ? "Checking the download…"
                         : "\(download.done.asFileSize) of \(download.total.asFileSize)")
                        .font(.system(size: 11)).foregroundStyle(Glass.label).monospacedDigit()
                    Button("Pause") { models.cancelDownload() }
                        .buttonStyle(PillButtonStyle(dark: true, height: 32))
                        .frame(maxWidth: .infinity)
                        .help("Stops the download. What has arrived is kept, and it continues from there.")
                }
            } else {
                Button(model.onDisk > 0 ? "Continue Download" : "Download \(model.bytes.asFileSize)") {
                    models.startDownload(model.id)
                }
                .buttonStyle(PillButtonStyle(kind: .prominent, dark: true, height: 36))
                .frame(maxWidth: .infinity)
                if model.onDisk > 0 {
                    Button("Delete What Was Downloaded") { models.remove(model.id) }
                        .buttonStyle(PillButtonStyle(dark: true, height: 32))
                        .frame(maxWidth: .infinity)
                }
            }
            if let problem = models.problem {
                Text(problem).font(.system(size: 11)).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func fact(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).frame(width: 16).foregroundStyle(Glass.label)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 12))
    }

    // MARK: - With the model installed

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("What should change? e.g. make the sky a pink sunset", text: $session.instruction, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(3...6)
                .font(.system(size: 13))
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.08)))
                .disabled(session.isRunning)
                .onSubmit(start)
                .accessibilityLabel("Instruction")

            HStack(spacing: 6) {
                ForEach(AIEditor.Quality.allCases, id: \.self) { quality in
                    let on = session.quality == quality
                    Button(quality.rawValue) { session.quality = quality }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: on ? .semibold : .regular))
                        .padding(.horizontal, 12)
                        .frame(height: 30)
                        .foregroundStyle(on ? Glass.darkCanvas : Color.white.opacity(0.85))
                        .background(Capsule().fill(on ? Color.white : Color.white.opacity(0.1)))
                        .accessibilityAddTraits(on ? .isSelected : [])
                        .disabled(session.isRunning)
                }
                Spacer(minLength: 0)
            }
            Toggle(isOn: $session.realistic) {
                Text("Keep it realistic").font(.system(size: 12))
            }
            .toggleStyle(.switch).controlSize(.mini)
            .disabled(session.isRunning)
            .help("Tells the model to change only what you asked and keep the rest as the original photo. Turn it off for a change of style, such as a painting or a cartoon.")
            if let sizeNote { note(sizeNote) }

            if session.isRunning {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(session.progress?.label ?? (queue.hasWork ? "Waiting for the edits ahead…" : "Starting…"))
                            .font(.system(size: 12))
                    }
                    Button("Stop", action: onCancel)
                        .buttonStyle(PillButtonStyle(dark: true, height: 32))
                        .frame(maxWidth: .infinity)
                }
            } else {
                Button(action: start) {
                    Label(hasResult ? "Edit Again" : "Edit", systemImage: "sparkles").frame(maxWidth: .infinity)
                }
                .buttonStyle(PillButtonStyle(kind: .prominent, dark: true, height: 36))
                .disabled(trimmed.isEmpty || photoSize == nil)
                Button(action: { if !trimmed.isEmpty { onQueue() } }) {
                    Label("Add to Queue", systemImage: "text.badge.plus")
                }
                .buttonStyle(PillButtonStyle(dark: true, height: 32))
                .frame(maxWidth: .infinity)
                .disabled(trimmed.isEmpty || photoSize == nil || !canQueue)
                .help(canQueue ? "Runs in the background and saves the result as a copy beside the photo, so you can go on to other photos"
                      : "Copies can't be saved here")
                if hasResult {
                    Button("Undo AI Edit", action: onUndo)
                        .buttonStyle(PillButtonStyle(dark: true, height: 32))
                        .frame(maxWidth: .infinity)
                }
            }
            if let problem = session.problem {
                Text(problem).font(.system(size: 11)).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            note("It runs on this Mac and takes a minute or more. The result is a new picture: Save Copy keeps the original as it is.")
            if queue.jobs.contains(where: \.saves) { queueList }
        }
    }

    // MARK: - The queue

    private var queueList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionHeading(title: "Queue")
                Spacer()
                if queue.jobs.contains(where: { $0.saves && !$0.state.isActive }) {
                    Button("Clear Finished") { queue.clear() }
                        .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Glass.label)
                }
            }
            ForEach(queue.jobs.filter(\.saves)) { job in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: symbol(job.state)).frame(width: 14)
                        .foregroundStyle(color(job.state)).font(.system(size: 11)).padding(.top, 2)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(job.title).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                        Text(job.instruction).font(.system(size: 11)).foregroundStyle(Glass.label).lineLimit(2)
                        Text(status(job.state)).font(.system(size: 11)).foregroundStyle(color(job.state))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    Button {
                        if job.state.isActive { queue.cancel(job.id) } else { queue.clear(job.id) }
                    } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)) }
                        .buttonStyle(.plain).foregroundStyle(Glass.label)
                        .help(job.state.isActive ? "Remove from the queue" : "Clear")
                        .accessibilityLabel(job.state.isActive ? "Remove \(job.title) from the queue" : "Clear \(job.title)")
                }
            }
            note("Each result is saved as a copy beside its photo. Quitting, or locking the vault, loses edits still waiting.")
        }
        .padding(.top, 4)
    }

    private func symbol(_ state: AIEditQueue.State) -> String {
        switch state {
        case .waiting: return "clock"
        case .running: return "sparkles"
        case .done: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    private func color(_ state: AIEditQueue.State) -> Color {
        switch state {
        case .waiting: return Glass.label
        case .running: return .white
        case .done: return .green
        case .failed: return .orange
        }
    }

    private func status(_ state: AIEditQueue.State) -> String {
        switch state {
        case .waiting: return "Waiting"
        case .running(let progress): return progress?.label ?? "Starting…"
        case .done: return "Saved as a copy"
        case .failed(let why): return why
        }
    }

    private var trimmed: String { session.instruction.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func start() {
        guard !trimmed.isEmpty, !session.isRunning else { return }
        onEdit()
    }

    /// Says how big the result will be when that is smaller than the photo.
    private var sizeNote: String? {
        guard let photoSize else { return nil }
        let result = AIEditor.resultSize(for: photoSize, maxPixels: session.quality.pixels)
        let text = "Result: \(result.width) × \(result.height)"
        guard result.width < Int(photoSize.width) else { return text }
        return text + ", smaller than the photo (\(Int(photoSize.width)) × \(Int(photoSize.height)))"
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(Glass.label)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Settings > AI Models: what is downloaded, how big it is, and removing it.
struct AIModelsTab: View {
    @ObservedObject private var models = AIModelStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsGroup(title: "Optional models, downloaded only when you ask") {
                ForEach(models.models) { model in
                    SettingsRow(title: model.name, subtitle: subtitle(model)) {
                        if let download = models.download, download.modelID == model.id {
                            ProgressView(value: download.fraction).frame(width: 90)
                            Button("Pause") { models.cancelDownload() }
                        } else if model.installed || model.onDisk > 0 {
                            if !model.installed { Button("Continue") { models.startDownload(model.id) } }
                            Button("Remove") {
                                AIEditor.shared.unload()
                                models.remove(model.id)
                            }
                        } else {
                            Button("Download \(model.bytes.asFileSize)") { models.startDownload(model.id) }
                        }
                    }
                    if model.id != models.models.last?.id { Divider().padding(.leading, 14) }
                }
            }
            if let problem = models.problem {
                Text(problem).font(.system(size: 11)).foregroundStyle(.orange).padding(.leading, 12)
            }
            Text("Models run on this Mac; photos are never sent anywhere. Downloads come from the host named beside each model, which will see this Mac's IP address. They are kept in ~/.imagethat/models and left out of backups.")
                .font(.system(size: 11)).foregroundStyle(Glass.label)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 12)
            Spacer(minLength: 0)
        }
        .padding(20)
        .onAppear { models.refresh() }
    }

    private func subtitle(_ model: AIModel) -> String {
        let state: String
        if let download = models.download, download.modelID == model.id {
            state = download.checking ? "Checking the download"
                : "\(download.done.asFileSize) of \(download.total.asFileSize)"
        } else if model.installed {
            state = "Installed · \(model.onDisk.asFileSize) on disk"
        } else if model.onDisk > 0 {
            state = "Part downloaded · \(model.onDisk.asFileSize) on disk"
        } else {
            state = "Not downloaded"
        }
        return "\(state) · \(model.license) · from \(model.source)"
    }
}

/// The AI views on their own, for the tests to render and look at.
@MainActor
public enum AIEditPreview {
    /// The AI tab of the edit panel, with the models kept in `models`.
    public static func panel(models: AIModelStore, instruction: String = "", hasResult: Bool = false,
                             queue: AIEditQueue? = nil) -> AnyView {
        let session = AIEditSession()
        session.instruction = instruction
        return AnyView(
            AIEditSection(session: session, models: models, photoSize: CGSize(width: 4032, height: 3024),
                          hasResult: hasResult, queue: queue ?? .shared, onEdit: {}, onCancel: {}, onUndo: {})
                .padding(16)
                .frame(width: 284)
                .foregroundStyle(.white)
                .background(Glass.darkCanvas)
        )
    }

    public static func settings() -> AnyView {
        AnyView(AIModelsTab().frame(width: 600, height: 300).background(Glass.lightCanvas))
    }
}
