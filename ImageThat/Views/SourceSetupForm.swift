import SwiftUI

/// The setup screen for any source type, one control per field. Setup errors
/// stay on this screen.
public struct SourceSetupForm: View {
    @EnvironmentObject var appState: AppState
    @State private var values: [String: String] = [:]
    @State private var error: String?
    @State private var submission: Task<Void, Never>?

    private let type: SourceTypeView
    private let onBack: () -> Void

    public init(type: SourceTypeView, onBack: @escaping () -> Void) {
        self.type = type
        self.onBack = onBack
    }

    /// Whether every required field has a value. A sign-in field has none to give.
    public static func isComplete(fields: [SourceField], values: [String: String]) -> Bool {
        fields.allSatisfy { field in
            !field.required || field.kind == .signin
                || !(values[field.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private var isSubmitting: Bool { submission != nil }
    private var complete: Bool { Self.isComplete(fields: type.fields, values: values) }
    private var hasSignIn: Bool { type.fields.contains { $0.kind == .signin } }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(type.name)
                .font(.title2)
                .fontWeight(.semibold)

            ForEach(type.fields) { field in
                control(for: field)
            }

            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if isSubmitting && !hasSignIn {
                    ProgressView().scaleEffect(0.6)
                }
                Button("Back") {
                    cancelSubmission()
                    onBack()
                }
                Spacer()
                Button("Cancel") {
                    cancelSubmission()
                    appState.setupType = nil
                    appState.showAddSource = false
                }
                .keyboardShortcut(.cancelAction)

                if !hasSignIn {
                    Button("Add") { submit() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!complete || isSubmitting)
                }
            }
        }
    }

    @ViewBuilder
    private func control(for field: SourceField) -> some View {
        switch field.kind {
        case .text:
            TextField(field.label, text: binding(for: field))
                .textFieldStyle(.roundedBorder)
        case .password:
            SecureField(field.label, text: binding(for: field))
                .textFieldStyle(.roundedBorder)
        case .folder:
            HStack {
                Text(values[field.id] ?? field.label)
                    .foregroundStyle(values[field.id] == nil ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Choose...") {
                    if let url = AppState.pickFolder(message: field.label) { values[field.id] = url.path }
                }
            }
        case .signin:
            HStack(spacing: 10) {
                Button(field.label) { submit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!complete || isSubmitting)
                if isSubmitting {
                    ProgressView().scaleEffect(0.6)
                    Text("Waiting for you to finish in the browser...")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func binding(for field: SourceField) -> Binding<String> {
        Binding(get: { values[field.id] ?? "" }, set: { values[field.id] = $0 })
    }

    private func submit() {
        error = nil
        let values = self.values
        submission = Task {
            do {
                try await appState.addSource(typeID: type.id, values: values)
                guard !Task.isCancelled else { return }
                appState.setupType = nil
                appState.showAddSource = false
            } catch {
                self.error = error.localizedDescription
            }
            submission = nil
        }
    }

    /// Go has no way to stop a sign-in, so the add finishes on its own; this
    /// only stops the app opening the source when it does.
    private func cancelSubmission() {
        submission?.cancel()
        submission = nil
    }
}
