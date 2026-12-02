import AppKit
import DesignSystem
import Observation
import SwiftUI

/// Git ▸ New Project…: a name and a parent folder (the first configured code root by default, so a containerised
/// project is inside the shared workspace's mounts), in a non-modal panel like the other git panels (UX rule 7,
/// NEON-15). Errors show in the panel, which stays open with what was typed.
@MainActor
@Observable
final class NewProjectModel {
    var name = ""
    var parent: String
    private(set) var error: String?
    private(set) var isCreating = false
    @ObservationIgnored private let create: @MainActor (_ name: String, _ parent: String) async throws -> String

    init(parent: String, create: @escaping @MainActor (_ name: String, _ parent: String) async throws -> String) {
        self.parent = parent
        self.create = create
    }

    /// The first code root (Settings ▸ Execution), else `~/BelloCode/Projects`.
    nonisolated static func defaultParent(codeRoots: [String], home: String = NSHomeDirectory()) -> String {
        guard let root = codeRoots.first(where: { !$0.isEmpty }) else { return (home as NSString).appendingPathComponent("BelloCode/Projects") }
        if root == "~" { return home }
        if root.hasPrefix("~/") { return (home as NSString).appendingPathComponent(String(root.dropFirst(2))) }
        return root
    }

    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// The folder as typed, trimmed and with a leading `~` expanded (NV4-02): `~/Code` is a valid parent.
    var resolvedParent: String { Self.resolve(parent, home: NSHomeDirectory()) }
    var canCreate: Bool { !trimmedName.isEmpty && resolvedParent.hasPrefix("/") && !isCreating }

    nonisolated static func resolve(_ typed: String, home: String) -> String {
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "~" { return home }
        if trimmed.hasPrefix("~/") { return (home as NSString).appendingPathComponent(String(trimmed.dropFirst(2))) }
        return trimmed
    }

    /// Creates the project; the new folder on success, nil (with `error` set) otherwise.
    func submit() async -> String? {
        guard canCreate else { return nil }
        isCreating = true
        error = nil
        defer { isCreating = false }
        do {
            return try await create(trimmedName, resolvedParent)
        } catch {
            self.error = (error as? any LocalizedError)?.errorDescription ?? "\(error)"
            return nil
        }
    }

    func chooseParent() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.directoryURL = URL(filePath: resolvedParent)
        // Above the floating New Project panel, or it opens behind it (NV4-02).
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated { self?.parent = url.path }
        }
    }
}

struct NewProjectView: View {
    @Bindable var model: NewProjectModel
    /// The new project's folder, or nil when cancelled.
    let close: (String?) -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.s10) {
            Text("New Project").font(.ds(.bodyEmph)).foregroundStyle(SwiftUI.Color.ds.text)
            TextField("", text: $model.name, prompt: Text("Project name"))
                .textFieldStyle(DSTextFieldStyle()).focused($focused).accessibilityLabel("Project name")
            HStack(spacing: DS.Space.s8) {
                TextField("", text: $model.parent).textFieldStyle(DSTextFieldStyle()).accessibilityLabel("Create in folder")
                Button("Choose…") { model.chooseParent() }.buttonStyle(DSButtonStyle(.outline, size: .small))
            }
            Text("A folder with git, a README and a first commit, added as a project.")
                .font(.ds(.meta)).foregroundStyle(SwiftUI.Color.ds.text3).fixedSize(horizontal: false, vertical: true)
            if let error = model.error {
                Label(error, systemImage: "exclamationmark.triangle").font(.ds(.label)).foregroundStyle(SwiftUI.Color.ds.dangerText)
            }
            HStack {
                Spacer()
                Button("Cancel") { close(nil) }.buttonStyle(DSButtonStyle(.ghost, size: .small)).keyboardShortcut(.cancelAction)
                Button(model.isCreating ? "Creating…" : "Create") {
                    Task { if let directory = await model.submit() { close(directory) } }
                }
                .buttonStyle(DSButtonStyle(.primary, size: .small, hint: "↩")).keyboardShortcut(.defaultAction).disabled(!model.canCreate)
            }
        }
        .font(.ds(.body))
        .padding(DS.Space.s16)
        .frame(width: 440)
        .onAppear { focused = true }
    }
}
