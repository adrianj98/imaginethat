import SwiftUI

/// The sidebar's list of every label in use; a click shows its files from all
/// open places.
struct LabelsSection: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        if appState.mediaSource != nil || !appState.allLabels.isEmpty || appState.scoredCount > 0 {
            Section {
                if appState.allLabels.isEmpty, appState.scoredCount == 0 {
                    Text("No labels yet").foregroundStyle(.secondary).padding(.horizontal, 6)
                }
                if appState.scoredCount > 0 {
                    row("Scored", systemImage: "star", count: appState.scoredCount, filter: TagFilter(minScore: 1))
                }
                ForEach(appState.allLabels) { label in
                    row(label.name, systemImage: "tag", count: label.count, filter: TagFilter(label: label.name))
                }
            } header: {
                HStack {
                    Text("Labels")
                    Spacer()
                    if appState.tagScans > 0 {
                        ProgressView().controlSize(.mini).help("Reading the labels in all folders")
                    } else {
                        Button { appState.syncLabelsNow() } label: {
                            Image(systemName: "arrow.clockwise").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Sync labels with the folders (⌘R)")
                        .accessibilityLabel("Sync labels")
                    }
                }
            }
        }
    }

    private func row(_ name: String, systemImage: String, count: Int, filter: TagFilter) -> some View {
        let isShown = (appState.mediaSource as? TagResultsSource)?.filter == filter
        return Button { appState.showEverywhere(filter) } label: {
            HStack {
                Label(name, systemImage: systemImage).lineLimit(1)
                Spacer()
                Text("\(count)").foregroundStyle(.secondary).monospacedDigit()
            }
            .fontWeight(isShown ? .semibold : .regular)
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show these files from every open folder and vault")
        .accessibilityAddTraits(isShown ? .isSelected : [])
    }
}

/// Labels matching the search, to open their files from everywhere.
struct LabelMatches: View {
    @EnvironmentObject var appState: AppState
    @Binding var searchText: String

    var body: some View {
        let typed = searchText.trimmingCharacters(in: .whitespaces)
        let labels = typed.isEmpty ? [] : appState.allLabels.filter { $0.name.localizedCaseInsensitiveContains(typed) }.prefix(8)
        if !labels.isEmpty {
            HStack(spacing: 8) {
                Text("Everywhere:").font(.system(size: 12)).foregroundStyle(.secondary)
                ForEach(labels) { label in
                    Button {
                        searchText = ""
                        appState.showEverywhere(TagFilter(label: label.name))
                    } label: {
                        Label("\(label.name)  \(label.count)", systemImage: "tag")
                    }
                    .buttonStyle(PillButtonStyle(height: 26))
                }
                Spacer(minLength: 0)
            }
            .padding(.bottom, 8)
        }
    }
}
