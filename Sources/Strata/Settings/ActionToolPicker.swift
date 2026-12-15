import SwiftUI

/// Keep the link the user chose, including a stable Homebrew bin path. Re-resolve it on every authorization.
struct ActionToolPicker: NSViewRepresentable {
    let choose: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: String(localized: "Choose…"), target: context.coordinator, action: #selector(Coordinator.open(_:)))
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.setContentHuggingPriority(.required, for: .horizontal)
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        button.isEnabled = context.environment.isEnabled
        context.coordinator.choose = choose
    }

    static func dismantleNSView(_ button: NSButton, coordinator: Coordinator) { coordinator.cancel() }

    final class Coordinator: NSObject {
        var choose: ((URL) -> Void)?
        private var panel: NSOpenPanel?

        @objc func open(_ button: NSButton) {
            guard panel == nil, button.isEnabled, let window = button.window, window.isVisible, window.attachedSheet == nil else { return }
            let picker = NSOpenPanel()
            picker.resolvesAliases = false
            picker.canChooseFiles = true
            picker.canChooseDirectories = false
            picker.allowsMultipleSelection = false
            picker.canCreateDirectories = false
            panel = picker
            picker.beginSheetModal(for: window) { [weak self, weak picker, weak window] response in
                guard let self, let picker, panel === picker else { return }
                panel = nil
                guard response == .OK, window != nil, let url = picker.url else { return }
                choose?(url)
            }
        }

        func cancel() {
            choose = nil
            let active = panel
            panel = nil
            active?.cancel(nil)
        }
    }
}
