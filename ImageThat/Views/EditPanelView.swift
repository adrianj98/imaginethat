import SwiftUI
import AppKit

enum EditMode: String, CaseIterable {
    case adjust = "Adjust"
    case looks = "Looks"
    case crop = "Crop"
}

/// Crop aspect presets; `ratio(for:)` resolves "Original" from the image.
enum CropAspect: String, CaseIterable {
    case free = "Free"
    case original = "Original"
    case fourThree = "4 : 3"
    case sixteenNine = "16 : 9"
    case square = "Square"

    func ratio(for size: CGSize) -> CGFloat? {
        switch self {
        case .free: return nil
        case .original: return size.height > 0 ? size.width / size.height : nil
        case .fourThree: return 4.0 / 3.0
        case .sixteenNine: return 16.0 / 9.0
        case .square: return 1
        }
    }
}

/// The floating controls card shown in place of Info while editing.
struct EditPanelView: View {
    @ObservedObject var pipeline: ImageEditingPipeline
    let mode: EditMode
    @Binding var aspect: CropAspect
    let fileName: String
    let isSourceWritable: Bool
    /// The source can keep edits beside the photo (an edit recipe).
    let keepsEdits: Bool
    var isVideo = false
    /// A video shows as it will play, not all of it with the crop frame.
    @Binding var videoPreview: Bool
    /// The video's playhead, for trim and keyframes.
    var clock: VideoClock? = nil
    /// Sets the light and colour sliders to suit the photo.
    var onAuto: (() -> Void)? = nil
    var isAutoRunning = false
    /// Said under the Auto button, e.g. when there was nothing to correct.
    var autoNote: String? = nil
    @ObservedObject private var myPresets = PresetLibrary.shared
    @State private var isNamingPreset = false
    @State private var presetName = ""
    @State private var looks: [Look] = LookLibrary.shared.looks
    @State private var lookProblems: [String] = LookLibrary.shared.problems

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            switch mode {
            case .adjust: ScrollView { adjustSection.padding(.trailing, 4) }.scrollIndicators(.never)
            case .looks: looksSection
            case .crop: cropSection
            }

            Spacer(minLength: 0)

            VStack(alignment: .leading, spacing: 12) {
                Button("Reset All") { pipeline.reset() }
                    .buttonStyle(PillButtonStyle(dark: true, height: 36))
                    .frame(maxWidth: .infinity)
                    .disabled(!pipeline.isModified)
                footnote
                    .font(.system(size: 11))
                    .foregroundStyle(Glass.label)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(18)
        .frame(maxHeight: .infinity, alignment: .top)
        .glassCard(dark: true)
    }

    private var footnote: Text {
        let base = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        let copyName = ext.isEmpty ? "\(base)-edited" : "\(base)-edited.\(ext)"
        let copy = Text("Save Copy").bold().foregroundColor(.white) + Text(" adds \(copyName) beside it.")
        if isVideo {
            return Text("Saved as you go.").bold().foregroundColor(.white)
                + Text(" The rotation, crop, keyframes and trim are kept beside the video. It plays that way here; the file itself isn't changed.")
        }
        guard isSourceWritable else { return copy }
        let replace = Text("Replace").bold().foregroundColor(.white) + Text(" writes the edits into the original. ")
        guard keepsEdits else { return replace + copy }
        return Text("Save").bold().foregroundColor(.white)
            + Text(" keeps the original and the edits beside it, to change or undo later. ") + replace + copy
    }

    private var adjustSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let onAuto {
                VStack(alignment: .leading, spacing: 6) {
                    Button(action: onAuto) {
                        HStack(spacing: 8) {
                            if isAutoRunning {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "wand.and.stars")
                            }
                            Text("Auto")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(PillButtonStyle(dark: true, height: 34))
                    .disabled(isAutoRunning)
                    .help("Correct light and colour; it sets the sliders below, so you can adjust or reset it")
                    if let autoNote {
                        Text(autoNote).font(.system(size: 11)).foregroundStyle(Glass.label)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                SectionHeading(title: "Fix")
                FlowLayout(spacing: 6) {
                    let current = pipeline.recipe
                    ForEach(EditPreset.all(for: current)) { preset in
                        chip(preset.name, on: preset.recipe == current) { pipeline.recipe = preset.recipe }
                    }
                }
            }
            myPresetsSection
            SectionHeading(title: "Light")
            slider("Exposure", value: $pipeline.exposure, range: -2...2, display: { $0 * 50 })
            slider("Brightness", value: $pipeline.brightness, range: -1...1, display: { $0 * 100 })
            slider("Contrast", value: $pipeline.contrast, range: 0...2, display: { ($0 - 1) * 100 })
            slider("Highlights", value: $pipeline.highlights, range: -1...1, display: { $0 * 100 })
            slider("Shadows", value: $pipeline.shadows, range: -1...1, display: { $0 * 100 })
            SectionHeading(title: "Color")
            slider("Saturation", value: $pipeline.saturation, range: 0...2, display: { ($0 - 1) * 100 })
            slider("Vibrance", value: $pipeline.vibrance, range: -1...1, display: { $0 * 100 })
            slider("Warmth", value: $pipeline.warmth, range: -1...1, display: { $0 * 100 })
            slider("Tint", value: $pipeline.tint, range: -1...1, display: { $0 * 100 })
            SectionHeading(title: "Detail")
            slider("Sharpness", value: $pipeline.sharpness, range: 0...1, display: { $0 * 100 })
            slider("Vignette", value: $pipeline.vignette, range: 0...1, display: { $0 * 100 })
        }
    }

    private var myPresetsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeading(title: "My Presets")
            if !myPresets.presets.isEmpty {
                FlowLayout(spacing: 6) {
                    let current = pipeline.recipe
                    ForEach(myPresets.presets) { preset in
                        let applied = current.withColor(of: preset.recipe)
                        chip(preset.name, on: applied == current) { pipeline.recipe = applied }
                            .help("Right-click to update or delete")
                            .contextMenu {
                                Button("Update to Current Settings") { myPresets.save(preset.name, pipeline.recipe) }
                                Button("Delete", role: .destructive) { myPresets.delete(preset) }
                            }
                    }
                }
            }
            Button {
                presetName = ""
                isNamingPreset = true
            } label: {
                Label("Save as Preset", systemImage: "plus").frame(maxWidth: .infinity)
            }
            .buttonStyle(PillButtonStyle(dark: true, height: 32))
            .disabled(EditRecipe().withColor(of: pipeline.recipe).isIdentity)
            .help("Keep these light, colour and look settings to use on other photos")
            if let problem = myPresets.problem {
                Text(problem).font(.system(size: 11)).foregroundStyle(.orange)
            }
        }
        .alert("Save as Preset", isPresented: $isNamingPreset) {
            TextField("Name", text: $presetName)
            Button("Save") { myPresets.save(presetName, pipeline.recipe) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Keeps the light, colour and look settings. A preset with the same name is replaced.")
        }
    }

    private var looksSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeading(title: "Look")
            ScrollView {
                VStack(spacing: 4) {
                    lookRow(id: nil, name: "None")
                    ForEach(looks) { look in lookRow(id: look.id, name: look.name) }
                    if let id = pipeline.look, !looks.contains(where: { $0.id == id }) {
                        // Saved with a look this Mac doesn't have; the photo shows without it.
                        lookRow(id: id, name: "\(id.split(separator: ":").last.map(String.init) ?? id) (missing)")
                    }
                }
            }
            .frame(maxHeight: 300)
            if pipeline.look != nil {
                slider("Amount", value: $pipeline.lookAmount, range: 0...1, display: { $0 * 100 })
            }
            Button("Open Looks Folder") {
                NSWorkspace.shared.open(LookLibrary.shared.folder)
            }
            .buttonStyle(PillButtonStyle(dark: true, height: 32))
            .frame(maxWidth: .infinity)
            .help("Put .cube look files in this folder; each one becomes a look here.")
            ForEach(lookProblems, id: \.self) { problem in
                Text(problem).font(.system(size: 11)).foregroundStyle(.orange)
            }
        }
        .onAppear {
            // Pick up .cube files added since the panel was last open.
            LookLibrary.shared.reload()
            looks = LookLibrary.shared.looks
            lookProblems = LookLibrary.shared.problems
        }
    }

    private func lookRow(id: String?, name: String) -> some View {
        let on = pipeline.look == id
        return Button {
            pipeline.look = id
            if id != nil && pipeline.lookAmount == 0 { pipeline.lookAmount = 1 }
        } label: {
            HStack {
                Text(name).lineLimit(1)
                Spacer()
                if on { Image(systemName: "checkmark") }
            }
            .font(.system(size: 13, weight: on ? .semibold : .regular))
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(on ? 0.16 : 0.05)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func slider(_ title: String, value: Binding<Float>, range: ClosedRange<Float>,
                        display: (Float) -> Float) -> some View {
        let shown = Int(display(value.wrappedValue).rounded())
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                Spacer()
                Text(shown > 0 ? "+\(shown)" : "\(shown)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .font(.system(size: 13))
            Slider(value: value, in: range)
                .tint(.white)
                .controlSize(.small)
                .accessibilityLabel(title)
        }
    }

    private var cropSection: some View {
        VStack(alignment: .leading, spacing: 22) {
            if isVideo {
                VStack(alignment: .leading, spacing: 10) {
                    SectionHeading(title: "Show")
                    HStack(spacing: 6) {
                        chip("Full Video", on: !videoPreview) { videoPreview = false }
                            .help("All of the picture, with the crop frame to drag")
                        chip("Preview", on: videoPreview) { videoPreview = true }
                            .help("The video as it will play: cropped, following its keyframes")
                    }
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                SectionHeading(title: "Rotate")
                HStack(spacing: 8) {
                    Button { rotate(by: -90) } label: {
                        Label("Left", systemImage: "rotate.left").frame(maxWidth: .infinity)
                    }
                    Button { rotate(by: 90) } label: {
                        Label("Right", systemImage: "rotate.right").frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(PillButtonStyle(dark: true, height: 36))
            }
            if isVideo, let clock {
                VideoTimingSection(pipeline: pipeline, clock: clock)
            }
            aspectSection
        }
    }

    private var aspectSection: some View {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeading(title: "Aspect")
                FlowLayout(spacing: 6) {
                    ForEach(CropAspect.allCases, id: \.self) { option in
                        let on = option == aspect
                        chip(option.rawValue, on: on) {
                            aspect = option
                            // A keyframed crop stays; the shape holds for the next frame drawn.
                            if pipeline.cropKeys == nil { pipeline.cropRect = nil }
                        }
                    }
                }
            }
    }

    private func chip(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: on ? .semibold : .regular))
            .padding(.horizontal, 12)
            .frame(height: 30)
            .foregroundStyle(on ? Glass.darkCanvas : Color.white.opacity(0.85))
            .background(Capsule().fill(on ? Color.white : Color.white.opacity(0.1)))
            .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func rotate(by degrees: Int) {
        // A crop is a fraction of the rotated frame, so it no longer applies.
        pipeline.cropRect = nil
        pipeline.cropKeys = nil
        pipeline.rotation = (pipeline.rotation + degrees + 360) % 360
    }
}
