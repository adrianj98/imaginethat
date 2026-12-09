import SwiftUI

/// A file's score and labels, to see and change.
struct TagEditor: View {
    @EnvironmentObject var appState: AppState
    let item: MediaItem
    var dark = false
    @State private var newLabel = ""
    @FocusState private var typing: Bool

    var body: some View {
        let tags = appState.tags(for: item)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 4) {
                SectionHeading(title: "Score")
                Spacer()
                ForEach(1...5, id: \.self) { n in
                    Button { appState.toggleScore(n, for: item) } label: {
                        Image(systemName: n <= tags.score ? "star.fill" : "star")
                            .font(.system(size: 14))
                            .foregroundStyle(n <= tags.score ? Color.yellow : Color.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Score \(n) (press \(n)); again to clear")
                    .accessibilityLabel(n == 1 ? "1 star" : "\(n) stars")
                    .accessibilityAddTraits(n == tags.score ? .isSelected : [])
                }
            }
            SectionHeading(title: "Labels")
            if !tags.labels.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(tags.labels, id: \.self) { label in
                        Button { appState.removeLabel(label, from: item) } label: {
                            HStack(spacing: 4) {
                                Text(label).lineLimit(1)
                                Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                            }
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .foregroundStyle(dark ? Color.white : Color.accentColor)
                            .background(Capsule().fill(dark ? Color.white.opacity(0.12) : Color.accentColor.opacity(0.14)))
                        }
                        .buttonStyle(.plain)
                        .help("Remove this label")
                        .accessibilityLabel("Remove label \(label)")
                    }
                }
            }
            HStack(spacing: 6) {
                TextField("Add a label", text: $newLabel)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .focused($typing)
                    .onSubmit {
                        appState.addLabel(newLabel, to: item)
                        newLabel = ""
                    }
                let others = appState.knownLabels.filter { !tags.has($0) }
                if !others.isEmpty {
                    Menu {
                        ForEach(others, id: \.self) { label in
                            Button(label) { appState.addLabel(label, to: item) }
                        }
                    } label: {
                        Image(systemName: "tag")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Labels used in this folder")
                }
            }
        }
        .onChange(of: item.url) { _, _ in
            newLabel = ""
            typing = false
        }
    }
}

extension AppState {
    /// Keys 1 to 5 score the selected file.
    func scoreKey(_ key: KeyPress) -> KeyPress.Result {
        guard key.modifiers.subtracting(.numericPad).isEmpty, let n = Int(key.characters), (1...5).contains(n),
              canTag, let item = selectedItem else { return .ignored }
        toggleScore(n, for: item)
        return .handled
    }
}
