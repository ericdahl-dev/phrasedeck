import SwiftUI

/// The computers on this device. Swipe to delete, which also clears the
/// computer's Keychain token.
struct ComputersView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var adding = false
    @State private var deleteError: String?

    var body: some View {
        NavigationStack {
            List {
                ForEach(model.helpers) { helper in
                    // The dot goes by the name, however tall the row. Its spacing is set, since the
                    // default shrinks next to a dongle's switch.
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        StatusDot(status: model.status(of: helper))
                        VStack(alignment: .leading) {
                            HStack {
                                Text(helper.name)
                                RouteLabel(route: model.statusRoute(of: helper))
                            }
                            if helper.dongle != nil {
                                // The dongle's Bluetooth state (#202): connected, or not in range.
                                Text(dongleState(of: helper)).font(.caption).foregroundStyle(.secondary)
                            } else if helper.port != Helper.defaultPort {
                                Text("port \(helper.port)").font(.caption).foregroundStyle(.secondary)
                            }
                            if helper.dongle != nil {
                                JigglerToggle(helper: helper)
                                FirmwareUpdate(helper: helper)
                            }
                        }
                    }
                }
                .onDelete { offsets in
                    // Stops at the first failure, which is shown; that computer stays.
                    for helper in offsets.map({ model.helpers[$0] }) {
                        if let error = model.delete(helper) { deleteError = error; break }
                    }
                }
            }
            .overlay {
                if model.helpers.isEmpty {
                    ContentUnavailableView("No computers", systemImage: "desktopcomputer",
                                           description: Text("Add one by its tailnet name."))
                }
            }
            .navigationTitle("Computers")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("Add", systemImage: "plus") { adding = true }
                }
            }
            .sheet(isPresented: $adding) { AddHelperView() }
            .alert("Couldn't remove the computer",
                   isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(deleteError ?? "")
            }
        }
    }

    private func dongleState(of helper: Helper) -> String {
        switch model.status(of: helper) {
        case .reachable: "USB dongle, connected"
        case .unreachable: "USB dongle, not in range"
        default: "USB dongle"
        }
    }
}

/// A dongle's mouse jiggler switch, shown once the dongle has said whether it's on. The dongle
/// keeps the setting, so it goes on without the phone.
private struct JigglerToggle: View {
    let helper: Helper

    @Environment(AppModel.self) private var model
    @State private var changing = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading) {
            if let on = model.jiggler(of: helper) {
                // A closure, not `set: change`: Xcode 26.6's compiler crashes on that in Release.
                Toggle(isOn: Binding(get: { on }, set: { change(to: $0) })) {
                    Text("Mouse jiggler")
                    Text("Moves the pointer one pixel now and then, so the computer doesn't go idle.")
                }
                .disabled(changing || model.status(of: helper) == .unreachable)
                .accessibilityIdentifier("computers.jiggler")
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
        }
        // Again when the dongle comes into range.
        .task(id: model.status(of: helper)) {
            await model.refreshJiggler(of: helper)
            // After it, not at once: the dongle answers one question at a time.
            await model.refreshFirmware(of: helper)
        }
    }

    private func change(to on: Bool) {
        changing = true
        Task {
            error = await model.setJiggler(on, of: helper)
            changing = false
        }
    }
}

/// Offers the app's newer firmware to a dongle, and follows the update.
private struct FirmwareUpdate: View {
    let helper: Helper

    @Environment(AppModel.self) private var model
    @State private var error: String?

    var body: some View {
        if let progress = model.firmwareProgress(of: helper) {
            VStack(alignment: .leading) {
                if progress < 1 {
                    ProgressView(value: progress) { Text("Updating the firmware") }
                    Text("Keep phrasedeck open and the dongle plugged in.").font(.caption).foregroundStyle(.secondary)
                } else {
                    ProgressView { Text("Restarting the dongle") }
                }
            }
            .accessibilityIdentifier("computers.firmwareProgress")
        } else if model.hasFirmwareUpdate(helper) {
            Button("Update the firmware") {
                error = nil
                Task { error = await model.updateFirmware(of: helper) }
            }
            .buttonStyle(.bordered)
            .disabled(model.status(of: helper) == .unreachable)
            .accessibilityIdentifier("computers.updateFirmware")
        }
        if let error {
            Text(error).font(.caption).foregroundStyle(.red).accessibilityIdentifier("computers.firmwareError")
        }
    }
}
