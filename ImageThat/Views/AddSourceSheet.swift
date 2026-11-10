import SwiftUI

/// Lists the source types; choosing one shows its setup.
public struct AddSourceSheet: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject private var bridge = SourceBridge.shared

    public init() {}

    private var types: [SourceTypeView] {
        bridge.types.sorted { $0.order < $1.order }
    }

    public var body: some View {
        Group {
            if let type = appState.setupType {
                SourceSetupForm(type: type) {
                    appState.setupType = nil
                }
            } else {
                typeList
            }
        }
        .padding(24)
        .frame(width: 420)
    }

    private var typeList: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add Source")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(spacing: 4) {
                ForEach(types) { type in
                    typeRow(type)
                }
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    appState.showAddSource = false
                }
                .keyboardShortcut(.cancelAction)
            }
        }
    }

    private func typeRow(_ type: SourceTypeView) -> some View {
        Button {
            appState.beginSetup(type)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: type.icon.isEmpty ? "folder" : type.icon)
                    .frame(width: 24)
                Text(type.name)
                Spacer()
                if !type.canAdd {
                    Text("Connected")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!type.canAdd)
    }
}
