import SwiftUI
import AVKit
import CoreGraphics

public struct DetailView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject private var shortcuts = ShortcutManager.shared
    @State private var currentImage: NSImage?
    @State private var sourceCGImage: CGImage?
    /// The photo as stored, before its saved edits; editing starts from this.
    @State private var originalImage: NSImage?
    @State private var originalCG: CGImage?
    /// The edits saved beside the photo, shown on top of the original.
    @State private var savedRecipe: EditRecipe?
    @State private var isAutoRunning = false
    @State private var autoNote: String?
    @State private var isLoadingMedia = false
    @GestureState private var dragOffset: CGFloat = 0
    @State private var zoom = ViewerZoom()
    @GestureState private var magnifyDelta: CGFloat = 1.0
    /// Drag in progress while zoomed; committed to `zoom` when it ends.
    @GestureState private var panDelta: CGSize = .zero
    @State private var stageSize: CGSize = .zero
    @State private var isFullScreen = false
    /// The window this viewer is in, reported by `WindowReader`.
    @State private var viewerWindow: NSWindow?

    // Copy to the clipboard
    @StateObject private var frameGrabber = VideoFrameGrabber()
    /// Select mode: dragging marks a rectangle to copy instead of panning.
    @State private var isSelecting = false
    /// The rectangle, as fractions of the photo or frame.
    @State private var selection: CGRect?
    @State private var copyNote: String?
    @State private var copyNoteTask: Task<Void, Never>?
    @State private var copyKeyMonitor: Any?
    /// Keyboard focus on the viewer: keys and Edit > Copy reach it through it.
    @FocusState private var viewerFocused: Bool

    // Editing state
    @State private var isEditing = false
    @State private var pipeline = ImageEditingPipeline()
    @State private var editPreview = EditPreview()
    @State private var editedImage: NSImage?
    @State private var editMode: EditMode = .adjust
    @State private var cropAspect: CropAspect = .free
    @State private var isSaving = false
    /// The AI tab's state, and the picture an AI edit made. While there is
    /// one, the sliders and saving work on it instead of the original.
    @StateObject private var ai = AIEditSession()
    @State private var aiBase: CGImage?
    private var editSourceCG: CGImage? { aiBase ?? originalCG }

    @AppStorage("viewerShowInfo") private var showInfo = true

    // Auto-hide arrows on mouse idle.
    @State private var showArrows = true
    @State private var arrowHideTask: Task<Void, Never>?

    private var isCropping: Bool { isEditing && editMode == .crop }
    private var panelVisible: Bool { isEditing || showInfo }
    private var trailingInset: CGFloat { panelVisible ? 316 : 16 }

    public init() {}

    public var body: some View {
        ZStack(alignment: .top) {
            Glass.darkCanvas.ignoresSafeArea()

            stage
                .padding(stageInsets)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .gesture(zoom.isZoomed || isEditing || isSelecting ? nil : swipeGesture)

            if isSelecting { selectionOverlay.padding(stageInsets) }

            if let copyNote {
                Text(copyNote)
                    .font(.system(size: 13, weight: .medium))
                    .padding(.horizontal, 16)
                    .frame(height: 36)
                    .glassCapsule(dark: true)
                    .padding(.bottom, 32)
                    .padding(.trailing, trailingInset - 16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                    .accessibilityAddTraits(.updatesFrequently)
            }

            if !isEditing && !isSelecting {
                // Navigation arrows (auto-hide on mouse idle, but stay
                // visible while the mouse is hovering over either button)
                HStack {
                    navButton(systemName: "chevron.left", help: "Previous", enabled: appState.selectedIndex > 0) {
                        appState.navigatePrevious()
                    }
                    .onHover { hovering in handleArrowHover(hovering) }
                    Spacer()
                    navButton(systemName: "chevron.right", help: "Next", enabled: appState.selectedIndex < appState.mediaItems.count - 1) {
                        appState.navigateNext()
                    }
                    .onHover { hovering in handleArrowHover(hovering) }
                }
                .padding(.leading, 24)
                .padding(.trailing, panelVisible ? 316 : 24)
                .frame(maxHeight: .infinity)
                .opacity(showArrows ? 1 : 0)
                .animation(.easeOut(duration: 0.25), value: showArrows)
            }

            MouseTrackingView(
                onMouseMoved: {
                    showArrows = true
                    scheduleArrowHide()
                },
                onMouseExited: { scheduleArrowHide() }
            )
            .allowsHitTesting(false)

            Group {
                if isEditing { editHeader } else { viewHeader }
            }
            .padding(.top, 16)
            .padding(.leading, 16)
            .padding(.trailing, trailingInset)

            if let item = appState.selectedItem {
                Group {
                    if isEditing {
                        EditPanelView(pipeline: pipeline, mode: editMode, aspect: $cropAspect,
                                      fileName: item.name, isSourceWritable: appState.isSourceWritable,
                                      keepsEdits: recipeStore != nil,
                                      onAuto: runAuto, isAutoRunning: isAutoRunning, autoNote: autoNote,
                                      ai: ai, aiPhotoSize: aiPhotoSize, hasAIResult: aiBase != nil,
                                      onAIEdit: runAIEdit, canQueueAI: appState.mediaSource is WritableMediaSource, onAIQueue: queueAIEdit,
                                      onAICancel: { if let id = ai.jobID { AIEditQueue.shared.cancel(id) } }, onAIUndo: undoAIEdit)
                    } else if showInfo {
                        ItemInfoCard(item: item, dark: true,
                                     image: item.mediaType == .image ? sourceCGImage : nil,
                                     loadsImage: false,
                                     location: locationLabel,
                                     footnote: infoFootnote(for: item))
                    }
                }
                .frame(width: 284)
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }

            if isEditing {
                Text(editHint)
                    .font(.system(size: 12))
                    .foregroundStyle(Glass.label)
                    .padding(.leading, 32)
                    .padding(.trailing, 316)
                    .padding(.bottom, 20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
        }
        .environment(\.colorScheme, .dark)
        .disabled(isSaving)
        .focusable()
        .focused($viewerFocused)
        .focusEffectDisabled()
        .onKeyPress(phases: .down) { keyPress in
            if shortcuts.matches(keyPress, action: .previousImage) {
                appState.navigatePrevious()
                return .handled
            }
            if shortcuts.matches(keyPress, action: .nextImage) {
                appState.navigateNext()
                return .handled
            }
            if shortcuts.matches(keyPress, action: .toggleFullScreen) {
                toggleFullScreen()
                return .handled
            }
            if shortcuts.matches(keyPress, action: .selectToCopy), !isEditing, mediaPixelSize != nil {
                if isSelecting { endSelecting() } else { startSelecting() }
                return .handled
            }
            if shortcuts.matches(keyPress, action: .zoomToFit) {
                zoom.reset()
                return .handled
            }
            if shortcuts.matches(keyPress, action: .backToGrid) {
                // Leave select mode, then fullscreen; the next press goes back to the grid.
                if isSelecting {
                    endSelecting()
                } else if isFullScreen {
                    toggleFullScreen()
                } else {
                    appState.exitDetail()
                }
                return .handled
            }
            return .ignored
        }
        .onCopyCommand { copyItemProviders() }
        .onChange(of: appState.selectedIndex) { _, _ in
            endSelecting()
            resetEditingState()
            zoom.reset()
            loadCurrentImage()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { note in
            if (note.object as? NSWindow) === viewerWindow { isFullScreen = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { note in
            if (note.object as? NSWindow) === viewerWindow { isFullScreen = false }
        }
        .onReceive(pipeline.objectWillChange) { _ in
            // objectWillChange fires before the value lands; render after it.
            DispatchQueue.main.async { updateEditedImage() }
        }
        .onChange(of: editMode) { _, _ in updateEditedImage() }
        .onChange(of: cropAspect) { _, _ in updateEditedImage() }
        .background(WindowReader { window in
            viewerWindow = window
            isFullScreen = window?.styleMask.contains(.fullScreen) ?? false
        })
        .onAppear {
            loadCurrentImage()
            scheduleArrowHide()
            installCopyKey()
        }
        .onDisappear {
            arrowHideTask?.cancel()
            if let copyKeyMonitor { NSEvent.removeMonitor(copyKeyMonitor) }
            copyKeyMonitor = nil
        }
    }

    // MARK: - Stage

    @ViewBuilder
    private var stage: some View {
        if let item = appState.selectedItem {
            let isVideo = item.mediaType == .video
            ZStack {
                if isVideo {
                    // The video zooms inside its own view, so the transport
                    // bar stays put and stays its normal size.
                    VideoPlayerView(item: item, zoomScale: liveScale, zoomOffset: liveOffset,
                                    frameGrabber: frameGrabber)
                } else {
                    imageView
                }

                if isCropping, let shown = editedImage ?? currentImage {
                    CropOverlayView(pipeline: pipeline, imageSize: shown.size,
                                    aspect: cropAspect.ratio(for: shown.size))
                }
            }
            .scaleEffect(isVideo ? 1 : liveScale)
            .offset(isVideo ? .zero : liveOffset)
            .background(GeometryReader { geo in
                Color.clear
                    .onAppear { stageSize = geo.size }
                    .onChange(of: geo.size) { _, size in
                        stageSize = size
                        zoom.pan(by: .zero, in: size) // re-clamp after a resize
                    }
            })
            .gesture(isSelecting ? nil : magnifyGesture)
            .gesture(zoom.isZoomed && !isCropping && !isSelecting ? panGesture : nil)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { location in
                guard !isEditing, !isSelecting else { return }
                let fromCentre = CGPoint(x: location.x - stageSize.width / 2,
                                         y: location.y - stageSize.height / 2)
                withAnimation(.easeOut(duration: 0.2)) { zoom.toggle(at: fromCentre, in: stageSize) }
            }
            .onScrollWheel { delta in
                guard !isCropping, !isSelecting else { return }
                zoom.zoom(by: 1 - delta.scrollingDeltaY * 0.01, in: stageSize)
            }
        }
    }

    /// Scale and offset as drawn right now, including a pinch or drag that
    /// hasn't ended.
    private var liveScale: CGFloat {
        max(ViewerZoom.minScale, min(zoom.scale * magnifyDelta, ViewerZoom.maxScale))
    }

    private var liveOffset: CGSize {
        zoom.offset(adding: panDelta, scaledBy: magnifyDelta, in: stageSize)
    }

    private var magnifyGesture: some Gesture {
        MagnificationGesture()
            .updating($magnifyDelta) { value, state, _ in state = value }
            .onEnded { value in
                zoom.zoom(by: value, in: stageSize)
            }
    }

    private var panGesture: some Gesture {
        DragGesture(minimumDistance: 2)
            .updating($panDelta) { value, state, _ in state = value.translation }
            .onEnded { value in zoom.pan(by: value.translation, in: stageSize) }
    }

    // MARK: - Copy

    private var stageInsets: EdgeInsets {
        EdgeInsets(top: 76, leading: 32, bottom: isEditing ? 44 : 16, trailing: panelVisible ? 316 : 32)
    }

    /// Pixel size of the photo or video frame on screen, once known.
    private var mediaPixelSize: CGSize? {
        guard let item = appState.selectedItem else { return nil }
        if item.mediaType == .video {
            return frameGrabber.displaySize == .zero ? nil : frameGrabber.displaySize
        }
        guard let image = currentImage, let cg = sourceCGImage else { return nil }
        // Same rule as MediaClipboard.upright: pixels may be stored unrotated.
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        let matches = (w > h) == (image.size.width > image.size.height) || image.size.width == image.size.height
        return matches ? CGSize(width: w, height: h) : CGSize(width: h, height: w)
    }

    /// Lies over the whole stage area. The stage itself can be smaller (a
    /// photo sizes to its fitted frame) and sits centred in it.
    @ViewBuilder
    private var selectionOverlay: some View {
        if let size = mediaPixelSize {
            GeometryReader { geo in
                let media = ViewerSelection.mediaRect(mediaSize: size, stage: stageSize,
                                                      scale: zoom.scale, offset: zoom.offset)
                SelectionOverlayView(selection: $selection,
                                     mediaRect: media.offsetBy(dx: (geo.size.width - stageSize.width) / 2,
                                                               dy: (geo.size.height - stageSize.height) / 2),
                                     pixelSize: size)
            }
        }
    }

    private var selectKeyLabel: String {
        shortcuts.bindings[.selectToCopy]?.displayString ?? "S"
    }

    private var copyHelp: String {
        if isSelecting && selection != nil { return "Copy Selection (⌘C)" }
        return appState.selectedItem?.mediaType == .video ? "Copy Frame (⌘C)" : "Copy Image (⌘C)"
    }

    private func startSelecting() {
        frameGrabber.player?.pause()
        selection = nil
        isSelecting = true
    }

    private func endSelecting() {
        isSelecting = false
        selection = nil
    }

    /// The photo or video frame on screen, cut to the selection if there is one.
    private func clipboardImage() -> CGImage? {
        guard let item = appState.selectedItem, !isEditing else { return nil }
        let full: CGImage?
        if item.mediaType == .video {
            full = frameGrabber.currentFrame()
        } else if let image = currentImage, let cg = sourceCGImage {
            full = MediaClipboard.upright(image, cgImage: cg)
        } else {
            full = nil
        }
        guard let full else { return nil }
        return MediaClipboard.crop(full, to: isSelecting ? selection : nil)
    }

    private func copyToClipboard() {
        guard let image = clipboardImage(), MediaClipboard.write(image) else {
            showCopyNote("Couldn't copy")
            return
        }
        noteCopied(image)
    }

    /// ⌘C in the viewer's window. SwiftUI's `onCopyCommand` alone stops
    /// being offered after the first copy (seen in the copy-ui harness), so
    /// the key is taken here; text being edited or selected keeps it.
    private func installCopyKey() {
        guard copyKeyMonitor == nil else { return }
        copyKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers == "c",
                  let window = viewerWindow, event.window === window,
                  !(window.firstResponder is NSText),
                  appState.viewMode == .detail, !isEditing, mediaPixelSize != nil else { return event }
            copyToClipboard()
            return nil
        }
    }

    /// Edit > Copy chosen from the menu. Nothing to copy (e.g. while editing) leaves the
    /// menu item off.
    private func copyItemProviders() -> [NSItemProvider] {
        guard let image = clipboardImage(), let provider = MediaClipboard.itemProvider(for: image) else { return [] }
        noteCopied(image)
        return [provider]
    }

    private func noteCopied(_ image: CGImage) {
        let what = isSelecting && selection != nil ? "Selection"
            : appState.selectedItem?.mediaType == .video ? "Frame" : "Image"
        showCopyNote("\(what) copied · \(image.width) × \(image.height)")
    }

    private func showCopyNote(_ text: String) {
        copyNoteTask?.cancel()
        withAnimation(.easeOut(duration: 0.15)) { copyNote = text }
        copyNoteTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.3)) { copyNote = nil }
        }
    }

    // MARK: - Fullscreen

    /// The window's own macOS fullscreen; the sidebar and toolbars stay.
    private func toggleFullScreen() {
        viewerWindow?.toggleFullScreen(nil)
    }

    // MARK: - Floating toolbars

    private var viewHeader: some View {
        HStack(spacing: 10) {
            SidebarToggle(dark: true)

            Button(action: { appState.exitDetail() }) {
                Label("Grid", systemImage: "square.grid.2x2")
                    .font(.system(size: 13))
                    .padding(.leading, 12)
                    .padding(.trailing, 16)
                    .frame(height: 40)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .glassCapsule(dark: true)
            .help("Back to grid")

            HStack(spacing: 6) {
                if let folder = folderName {
                    Text(folder).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.tertiary)
                }
                Text(appState.selectedItem?.name ?? "")
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(appState.currentItemLabel)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 6)
                    .fixedSize()
            }
            .padding(.horizontal, 16)
            .glassCapsule(dark: true)

            Spacer(minLength: 0)

            HStack(spacing: 2) {
                GlassIconButton(systemImage: "minus", help: "Zoom Out", dark: true) {
                    zoom.zoom(by: 1 / 1.25, in: stageSize)
                }
                Button(action: { zoom.reset() }) {
                    Text(zoom.isZoomed ? "\(Int((zoom.scale * 100).rounded()))%" : "Fit")
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .frame(minWidth: 44, minHeight: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Zoom to Fit")
                GlassIconButton(systemImage: "plus", help: "Zoom In", dark: true) {
                    zoom.zoom(by: 1.25, in: stageSize)
                }
                GlassIconButton(systemImage: isFullScreen ? "arrow.down.right.and.arrow.up.left"
                                                          : "arrow.up.left.and.arrow.down.right",
                                help: isFullScreen ? "Exit Full Screen" : "Enter Full Screen",
                                isOn: isFullScreen, dark: true) {
                    toggleFullScreen()
                }
            }
            .padding(.horizontal, 4)
            .glassCapsule(dark: true)

            HStack(spacing: 2) {
                GlassIconButton(systemImage: "rectangle.dashed",
                                help: isSelecting ? "Stop Selecting (\(selectKeyLabel))"
                                                  : "Select Part to Copy (\(selectKeyLabel))",
                                isOn: isSelecting, dark: true) {
                    if isSelecting { endSelecting() } else { startSelecting() }
                }
                .disabled(mediaPixelSize == nil)
                .opacity(mediaPixelSize == nil ? 0.4 : 1)
                GlassIconButton(systemImage: "doc.on.doc", help: copyHelp, dark: true) {
                    copyToClipboard()
                }
                .disabled(mediaPixelSize == nil)
                .opacity(mediaPixelSize == nil ? 0.4 : 1)
            }
            .padding(.horizontal, 4)
            .glassCapsule(dark: true)

            HStack(spacing: 2) {
                GlassIconButton(systemImage: "pencil", help: "Edit — images only", dark: true) {
                    endSelecting()
                    zoom.reset()
                    editMode = .adjust
                    isEditing = true
                    pipeline.begin(with: savedRecipe)
                }
                .disabled(appState.selectedItem?.mediaType != .image)
                .opacity(appState.selectedItem?.mediaType == .image ? 1 : 0.4)
                GlassIconButton(systemImage: "sidebar.right", help: showInfo ? "Hide Info" : "Show Info", isOn: showInfo, dark: true) {
                    withAnimation(.easeOut(duration: 0.2)) { showInfo.toggle() }
                }
                .keyboardShortcut("i", modifiers: [.option, .command])
            }
            .padding(.horizontal, 4)
            .glassCapsule(dark: true)
        }
        .frame(height: 48)
    }

    private var editHeader: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Text(appState.selectedItem?.name ?? "")
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                if pipeline.hasUnsavedChanges || aiBase != nil {
                    Text("Edited").font(.system(size: 12)).foregroundStyle(Glass.edited).padding(.leading, 6)
                }
            }
            .padding(.horizontal, 16)
            .glassCapsule(dark: true)

            Spacer(minLength: 0)

            HStack(spacing: 2) {
                ForEach(EditMode.allCases, id: \.self) { mode in
                    Button(mode.rawValue) { editMode = mode }
                        .buttonStyle(.plain)
                        .font(.system(size: 13, weight: .medium))
                        .padding(.horizontal, 16)
                        .frame(height: 32)
                        .background(Capsule().fill(editMode == mode ? Color.white.opacity(0.16) : .clear))
                        .contentShape(Capsule())
                        .accessibilityAddTraits(editMode == mode ? .isSelected : [])
                }
            }
            .padding(.horizontal, 4)
            .glassCapsule(dark: true)

            Spacer(minLength: 0)

            HStack(spacing: 2) {
                Button("Cancel") { resetEditingState() }
                    .buttonStyle(PillButtonStyle(kind: .quiet, dark: true))
                    .keyboardShortcut(.cancelAction)
                Button("Save Copy") { save { await saveImageCopy() } }
                    .buttonStyle(PillButtonStyle(kind: appState.isSourceWritable && aiBase == nil ? .quiet : .prominent, dark: true))
                    .help("Save the edited photo as a new file beside the original")
                    .disabled(ai.isRunning)
                if appState.isSourceWritable {
                    Button("Replace") { save { await saveImageReplace() } }
                        .buttonStyle(PillButtonStyle(kind: recipeStore == nil ? .prominent : .quiet, dark: true))
                        .help("Write the edits into the original file; they can't be undone afterwards")
                        .disabled(ai.isRunning)
                }
                if recipeStore != nil {
                    // An AI edit makes new pixels, which a recipe of slider
                    // settings can't hold: it is saved as a copy or a replacement.
                    Button("Save") { save { await saveRecipe() } }
                        .buttonStyle(PillButtonStyle(kind: aiBase == nil ? .prominent : .quiet, dark: true))
                        .disabled(!pipeline.hasUnsavedChanges || aiBase != nil || ai.isRunning)
                        .help(aiBase == nil ? "Keep the original and save the edits beside it, to change or undo later"
                              : "An AI edit can't be kept as undoable settings; use Save Copy or Replace")
                }
            }
            .padding(.horizontal, 4)
            .glassCapsule(dark: true)
        }
        .frame(height: 48)
    }

    private var folderName: String? {
        guard let source = appState.mediaSource else { return nil }
        let last = source.currentPath.split(separator: "/").last.map(String.init)
        return last ?? source.rootDisplayName
    }

    private var locationLabel: String? {
        guard let source = appState.mediaSource else { return nil }
        let path = source.currentPath
        return path.isEmpty ? source.rootDisplayName : "\(source.rootDisplayName) / \(path)"
    }

    private func infoFootnote(for item: MediaItem) -> String? {
        let encrypted = appState.mediaSource is VaultSource || appState.mediaSource is DriveVaultSource
            || appState.mediaSource is RemoteVaultSource
        guard encrypted else { return nil }
        return item.mediaType == .video
            ? "Streamed out of the vault and decrypted in small ranges as it plays."
            : "Decrypted in memory only."
    }

    private var editHint: String {
        let size = (editedImage ?? currentImage).map { "\(Int($0.size.width)) × \(Int($0.size.height))" } ?? ""
        if isCropping {
            guard let crop = pipeline.cropRect, let shown = editedImage ?? currentImage else {
                return "Drag across the image to crop"
            }
            let w = Int(crop.width * shown.size.width), h = Int(crop.height * shown.size.height)
            return "Drag across the image to crop · \(w) × \(h) selected"
        }
        if editMode == .ai {
            if ai.isRunning { return "Editing on this Mac. The photo stays in memory." }
            return aiBase == nil ? "Type what to change. The edit runs on this Mac."
                : "AI edit shown · \(size). The sliders now adjust this picture."
        }
        return size.isEmpty ? "Edits preview live" : "Edits preview live · \(size)"
    }

    @ViewBuilder
    private var imageView: some View {
        if isLoadingMedia {
            ProgressView()
                .progressViewStyle(.circular)
                .scaleEffect(1.5)
        } else if let image = editedImage ?? currentImage {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .shadow(color: .black.opacity(0.6), radius: 30, y: 20)
                .offset(x: dragOffset)
        }
    }

    private var swipeGesture: some Gesture {
        DragGesture(minimumDistance: 50)
            .updating($dragOffset) { value, state, _ in
                state = value.translation.width
            }
            .onEnded { value in
                let threshold: CGFloat = 100
                if value.translation.width > threshold {
                    appState.navigatePrevious()
                } else if value.translation.width < -threshold {
                    appState.navigateNext()
                }
            }
    }

    private func navButton(systemName: String, help: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .glassCard(dark: true, radius: 22)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .opacity(enabled ? 1 : 0.3)
        .disabled(!enabled)
    }

    private func scheduleArrowHide() {
        arrowHideTask?.cancel()
        arrowHideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled {
                showArrows = false
            }
        }
    }

    private func handleArrowHover(_ hovering: Bool) {
        if hovering {
            // Mouse is over a nav button — keep the arrows visible until it leaves.
            arrowHideTask?.cancel()
            showArrows = true
        } else {
            scheduleArrowHide()
        }
    }

    private func loadCurrentImage() {
        savedRecipe = nil
        guard let item = appState.selectedItem, item.mediaType == .image else {
            currentImage = nil
            sourceCGImage = nil
            originalImage = nil
            originalCG = nil
            return
        }

        // Use preloaded image if available for instant display
        if let preloaded = appState.popPreloadedImage(for: item) {
            setCurrentImage(preloaded, for: item)
            scheduleNextPreload()
            return
        }

        isLoadingMedia = true
        sourceCGImage = nil
        originalCG = nil
        Task(priority: .userInitiated) {
            guard let source = appState.mediaSource else { return }
            do {
                let image = try await source.loadImage(for: item)
                setCurrentImage(image, for: item)
            } catch {
                self.currentImage = nil
                self.sourceCGImage = nil
                self.originalImage = nil
                self.originalCG = nil
            }
            isLoadingMedia = false
            scheduleNextPreload()
        }
    }

    private func setCurrentImage(_ image: NSImage, for item: MediaItem) {
        var cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        if cg == nil, let tiffData = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiffData) {
            cg = bitmap.cgImage
        }
        // Editing works on these pixels, so they have to be the right way up.
        if let raw = cg { cg = MediaClipboard.upright(image, cgImage: raw) ?? raw }
        originalImage = image
        originalCG = cg
        currentImage = image
        sourceCGImage = cg
        loadSavedRecipe(for: item)
    }

    /// The source that keeps edit recipes, when the photo can have them.
    private var recipeStore: EditRecipeStore? {
        guard appState.isSourceWritable else { return nil }
        return appState.mediaSource as? EditRecipeStore
    }

    /// Shows the photo with the edits saved beside it, if it has any.
    private func loadSavedRecipe(for item: MediaItem) {
        guard let store = appState.mediaSource as? EditRecipeStore else { return }
        Task {
            guard let recipe = try? await store.loadEditRecipe(for: item), !recipe.isIdentity,
                  appState.selectedItem?.url == item.url, !isEditing else { return }
            savedRecipe = recipe
            await showEdits(recipe)
        }
    }

    /// Puts the original with `recipe` on screen (the original alone for nil).
    /// What's on screen is also what Copy and Select copy.
    private func showEdits(_ recipe: EditRecipe?) async {
        guard let original = originalCG, let originalImage else { return }
        guard let recipe, !recipe.isIdentity else {
            currentImage = originalImage
            sourceCGImage = original
            return
        }
        let rendered = await Task.detached(priority: .userInitiated) {
            ImageEditingPipeline.render(recipe, source: original)
        }.value
        guard let rendered, originalCG === original else { return }
        sourceCGImage = rendered
        currentImage = NSImage(cgImage: rendered, size: .zero)
    }

    private func scheduleNextPreload() {
        guard let next = appState.nextItem else { return }
        appState.prefetch(next)
    }

    private func updateEditedImage() {
        guard let sourceCG = editSourceCG else { return }
        guard isEditing else {
            editPreview.stop()
            editedImage = nil
            return
        }
        editPreview.show(pipeline.recipe, of: sourceCG, includeCrop: !isCropping) { editedImage = $0 }
    }

    /// Sets the sliders to suit the photo, worked out off the main thread.
    private func runAuto() {
        guard let original = editSourceCG, !isAutoRunning else { return }
        let current = pipeline.recipe
        isAutoRunning = true
        autoNote = nil
        Task {
            let suggested = await Task.detached(priority: .userInitiated) {
                EditPixels(original, maxSide: 512)?.auto(current)
            }.value
            isAutoRunning = false
            // The photo may have changed, or editing ended, while it worked.
            guard isEditing, editSourceCG === original else { return }
            if let suggested, suggested != current {
                pipeline.recipe = suggested
            } else {
                autoNote = "This photo already looks balanced."
            }
        }
    }

    /// The size of the picture an AI edit would start from: what is on screen.
    private var aiPhotoSize: CGSize? {
        guard let cg = editSourceCG else { return nil }
        var size = CGSize(width: cg.width, height: cg.height)
        if pipeline.rotation % 180 != 0 { size = CGSize(width: size.height, height: size.width) }
        if let crop = pipeline.cropRect { size = CGSize(width: size.width * crop.width, height: size.height * crop.height) }
        return size
    }

    /// Changes the picture as the typed instruction asks, on this Mac. It
    /// starts from what is on screen, so the sliders, look and crop so far
    /// become part of the result and the sliders start again from zero.
    private func runAIEdit() {
        guard let base = editSourceCG, let photo = originalCG, !ai.isRunning else { return }
        let instruction = ai.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instruction.isEmpty else { return }
        let recipe = pipeline.recipe, quality = ai.quality, realistic = ai.realistic, session = ai
        let id = UUID(), title = appState.selectedItem?.name ?? ""
        ai.jobID = id
        ai.isRunning = true
        ai.problem = nil
        ai.progress = nil
        Task {
            // A newer edit may have started by the time this one ends.
            defer { if session.jobID == id { session.isRunning = false; session.jobID = nil } }
            do {
                guard let shown = await Self.shown(recipe, of: base, quality) else {
                    throw AIEditError.failed("the photo could not be read")
                }
                let result = try await AIEditQueue.shared.result(id: id, title: title, image: shown, instruction: instruction,
                                                                 quality: quality, realistic: realistic) { progress in
                    if session.jobID == id { session.progress = progress }
                }
                // The photo may have changed, or editing ended, while it worked.
                guard isEditing, originalCG === photo, session.jobID == id else { return }
                aiBase = result
                pipeline.recipe = EditRecipe()
                updateEditedImage()
            } catch AIEditError.cancelled {
            } catch {
                if session.jobID == id { ai.problem = error.localizedDescription }
            }
        }
    }

    /// What is on screen, at the size the model works at.
    private static func shown(_ recipe: EditRecipe, of base: CGImage, _ quality: AIEditor.Quality) async -> CGImage? {
        await Task.detached(priority: .userInitiated) {
            let shown = recipe.isIdentity ? base : ImageEditingPipeline.render(recipe, source: base)
            return shown.map { AIEditor.prepared($0, quality: quality) }
        }.value
    }

    /// Adds the typed edit to the queue and leaves it to finish by itself:
    /// its result is saved as a copy beside the photo, wherever the viewer is
    /// by then. The instruction is cleared for the next one.
    private func queueAIEdit() {
        guard let base = editSourceCG, let item = appState.selectedItem,
              let source = appState.mediaSource as? WritableMediaSource else { return }
        let instruction = ai.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instruction.isEmpty else { return }
        let recipe = pipeline.recipe, quality = ai.quality, realistic = ai.realistic, appState = appState
        let format = item.url.pathExtension.lowercased() == "png" ? "png" : "jpeg"
        ai.instruction = ""
        ai.problem = nil
        Task {
            guard let shown = await Self.shown(recipe, of: base, quality) else {
                ai.problem = "The photo could not be read."
                return
            }
            AIEditQueue.shared.add(title: item.name, image: shown, instruction: instruction, quality: quality,
                                   realistic: realistic) { result in
                let original = try await source.originalData(for: item)
                let data = await Task.detached(priority: .userInitiated) {
                    ImageEditingPipeline.exportData(EditRecipe(), source: result, format: format, original: original)
                }.value
                guard !data.isEmpty else { throw MediaError.failedToLoadImage(item.name) }
                // Its own name each time, so one result never replaces another.
                let copy = try await source.saveImageCopy(data, for: item, suffix: AIEditQueue.copySuffix())
                // Shown at once if that folder is still the one open.
                if appState.mediaSource as AnyObject? === source as AnyObject { appState.insertMediaItem(copy, after: item) }
            }
        }
    }

    /// Goes back to the photo as it was before any AI edit.
    private func undoAIEdit() {
        aiBase = nil
        updateEditedImage()
    }

    private func resetEditingState() {
        // Only this panel's own edit stops; queued ones carry on. The queue
        // frees the model once it has been idle for a while.
        if let id = ai.jobID { AIEditQueue.shared.cancel(id) }
        aiBase = nil
        ai.reset()
        autoNote = nil
        isEditing = false
        editMode = .adjust
        cropAspect = .free
        pipeline.clear()
        editPreview.stop()
        editedImage = nil
    }

    private func save(_ work: @escaping () async -> Void) {
        isSaving = true
        Task {
            await work()
            isSaving = false
        }
    }

    /// Keeps the original and saves the edits beside it.
    private func saveRecipe() async {
        guard let item = appState.selectedItem, let store = recipeStore else { return }
        let recipe = pipeline.recipe
        do {
            try await store.saveEditRecipe(recipe, for: item)
            appState.invalidateThumbnail(for: item)
            guard appState.selectedItem?.url == item.url else { return }
            savedRecipe = recipe.isIdentity ? nil : recipe
            resetEditingState()
            await showEdits(savedRecipe)
        } catch {
            appState.errorMessage = "Failed to save edits: \(error.localizedDescription)"
        }
    }

    /// Writes the edits into the original; any saved edits are then part of it.
    private func saveImageReplace() async {
        guard let item = appState.selectedItem, let source = appState.mediaSource as? WritableMediaSource else { return }
        guard let sourceCG = editSourceCG, let photo = originalCG else { return }

        let format = item.url.pathExtension.lowercased() == "png" ? "png" : "jpeg"
        let recipe = pipeline.recipe

        do {
            let imageData = try await export(recipe, sourceCG, format, item, source)
            try await source.saveImage(imageData, for: item)
            // The edits are in the pixels now; a recipe would apply them twice.
            if let store = appState.mediaSource as? EditRecipeStore {
                try await store.saveEditRecipe(nil, for: item)
            }
            appState.invalidateThumbnail(for: item)
            // Another photo may be on screen by now.
            guard originalCG === photo else { return }
            if let baked = ImageEditingPipeline.render(recipe, source: sourceCG) {
                originalCG = baked
                originalImage = NSImage(cgImage: baked, size: .zero)
            }
            savedRecipe = nil
            resetEditingState()
            await showEdits(nil)
        } catch {
            appState.errorMessage = "Failed to save image: \(error.localizedDescription)"
        }
    }

    /// The edited photo's file, made off the main thread. It fails rather than
    /// leave out the original's date and place.
    private func export(_ recipe: EditRecipe, _ cg: CGImage, _ format: String,
                        _ item: MediaItem, _ source: any WritableMediaSource) async throws -> Data {
        let original = try await source.originalData(for: item)
        let data = await Task.detached(priority: .userInitiated) {
            ImageEditingPipeline.exportData(recipe, source: cg, format: format, original: original)
        }.value
        guard !data.isEmpty else { throw MediaError.failedToLoadImage(item.name) }
        return data
    }

    private func saveImageCopy() async {
        guard let item = appState.selectedItem, let source = appState.mediaSource as? WritableMediaSource else { return }
        guard let sourceCG = editSourceCG else { return }

        let format = item.url.pathExtension.lowercased() == "png" ? "png" : "jpeg"
        let recipe = pipeline.recipe

        do {
            let imageData = try await export(recipe, sourceCG, format, item, source)
            let newItem = try await source.saveImageCopy(imageData, for: item, suffix: "-edited")
            appState.insertMediaItem(newItem, after: item)
            resetEditingState()
        } catch {
            appState.errorMessage = "Failed to save image copy: \(error.localizedDescription)"
        }
    }
}

extension View {
    func onScrollWheel(_ handler: @escaping (NSEvent) -> Void) -> some View {
        return self.background(ScrollWheelHandler(handler: handler))
    }
}

struct ScrollWheelHandler: NSViewRepresentable {
    let handler: (NSEvent) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = ScrollWheelView(handler: handler)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

class ScrollWheelView: NSView {
    let handler: (NSEvent) -> Void

    init(handler: @escaping (NSEvent) -> Void) {
        self.handler = handler
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func scrollWheel(with event: NSEvent) {
        handler(event)
        super.scrollWheel(with: event)
    }
}

/// Tells SwiftUI which window a view is in. `NSApp.mainWindow` is not a
/// substitute: it can be nil, or another window such as Copies.
struct WindowReader: NSViewRepresentable {
    let onChange: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView { ReaderView(onChange: onChange) }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class ReaderView: NSView {
        let onChange: (NSWindow?) -> Void

        init(onChange: @escaping (NSWindow?) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // After the current view update; state can't change during one.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.onChange(self.window)
            }
        }
    }
}
