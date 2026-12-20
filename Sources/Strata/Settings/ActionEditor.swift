import SwiftUI
import StrataActions
import StrataTheme

struct ActionEditor: View {
    private enum Lookup: Equatable {
        case tool(URL), shortcuts
    }

    private let actions: [CustomAction]
    private let targets: ActionTargets
    private let save: (CustomAction) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ActionDraft
    @State private var lookup: Lookup?
    @State private var shortcuts: [CustomAction.Shortcut] = []
    @State private var repeatedNames: Set<String> = []
    @State private var problem: String?
    @State private var saving: CustomAction?

    init(draft: ActionDraft, actions: [CustomAction], targets: ActionTargets, save: @escaping (CustomAction) async throws -> Void) {
        _draft = State(initialValue: draft)
        self.actions = actions
        self.targets = targets
        self.save = save
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Form {
                Section {
                    TextField(String(localized: "Name"), text: $draft.name)
                    if !draft.cleanName.isEmpty, !draft.validName(among: actions) { warning(ActionError.name.localizedDescription) }
                    symbols
                }
                Section {
                    filters
                }
                Section {
                    destination
                } footer: {
                    Text(String(localized: "Runs once with every selected path. All items must match."))
                }
            }
            .formStyle(.grouped)
            .fixedSize(horizontal: false, vertical: true)
            .modifier(ThemedFormBackground())
            if let problem { warning(problem).padding(.horizontal, 22) }
            HStack {
                if saving != nil || lookup != nil { ProgressView().controlSize(.small) }
                Spacer()
                Button(String(localized: "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(String(localized: "Save")) {
                    do { saving = try draft.definition(among: actions) }
                    catch { problem = error.localizedDescription }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(lookup != nil || (try? draft.definition(among: actions)) == nil)
            }.padding(.horizontal, 20).padding(.vertical, 16)
        }
        .frame(width: 536)
        .modifier(ThemedFormBackground())
        .disabled(saving != nil)
        .interactiveDismissDisabled()
        .onChange(of: draft.kind, initial: true) { _, kind in
            problem = nil
            lookup = kind == .shortcut ? .shortcuts : nil
        }
        .task(id: lookup) { if let lookup { await resolve(lookup) } }
        .task(id: saving?.id) { if let saving { await commit(saving) } }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: draft.symbol)
                .font(.system(size: 23, weight: .medium))
                .foregroundStyle(.tint)
                .frame(width: 46, height: 46)
                .background(.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: draft.cleanName.isEmpty ? String(localized: "New Action") : draft.cleanName)
                    .font(.title3.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                Text(String(localized: "Custom Actions")).foregroundStyle(.secondary)
            }
            Spacer()
            Toggle(String(localized: "Enabled"), isOn: $draft.enabled).toggleStyle(.switch).controlSize(.small)
        }
        .padding(.horizontal, 22).padding(.top, 20)
    }

    private var symbols: some View {
        LabeledContent(String(localized: "Icon")) {
            LazyVGrid(columns: Array(repeating: SwiftUI.GridItem(.fixed(27), spacing: 3), count: 12), spacing: 3) {
                ForEach(CustomAction.symbols, id: \.self) { symbol in
                    let selected = draft.symbol == symbol
                    Button { draft.symbol = symbol } label: {
                        Image(systemName: symbol).frame(width: 27, height: 27)
                            .background(.tint.opacity(selected ? 0.18 : 0), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }.fixedSize()
        }
    }

    @ViewBuilder private var filters: some View {
        Picker(String(localized: "Show for"), selection: $draft.scope) {
            ForEach(CustomAction.Scope.allCases, id: \.self) { scope in Text(verbatim: scope.title).tag(scope) }
        }.pickerStyle(.segmented)
        if draft.scope != .folders {
            Picker(String(localized: "File extensions"), selection: $draft.filtered) {
                Text(String(localized: "Any")).tag(false)
                Text(String(localized: "Only these")).tag(true)
            }
            if draft.filtered {
                TextField(String(localized: "Extensions"), text: $draft.extensions, prompt: Text(verbatim: "jpg, png, pdf"))
                if (try? CustomAction.extensions(from: draft.extensions)) == nil { warning(ActionError.extensions.localizedDescription) }
            }
        }
        if draft.scope != .files {
            Toggle(String(localized: "Also show on folder backgrounds"), isOn: $draft.onBackground)
        }
    }

    @ViewBuilder private var destination: some View {
        Picker(String(localized: "Run"), selection: $draft.kind) {
            Text(String(localized: "Script or Tool")).tag(ActionDraft.Kind.tool)
            Text(String(localized: "Shortcut")).tag(ActionDraft.Kind.shortcut)
        }.pickerStyle(.segmented)
        switch draft.kind {
        case .tool:
            HStack {
                if let tool = draft.tool {
                    VStack(alignment: .leading, spacing: 3) {
                        path(tool.path)
                        if !tool.path.utf8.elementsEqual(tool.resolvedPath.utf8) { path(tool.resolvedPath).foregroundStyle(.secondary) }
                    }
                } else {
                    Text(String(localized: "Choose an executable script or tool.")).foregroundStyle(.secondary)
                }
                Spacer()
                ActionToolPicker {
                    draft.tool = nil
                    lookup = .tool($0)
                }.fixedSize().disabled(lookup != nil)
            }
        case .shortcut:
            HStack {
                Picker(String(localized: "Shortcut"), selection: Binding(
                    get: { shortcuts.isEmpty ? nil : draft.shortcut?.id },
                    set: { id in draft.shortcut = shortcuts.first { $0.id == id } }
                )) {
                    Text(String(localized: "Choose…")).tag(UUID?.none)
                    ForEach(shortcuts) { shortcut in
                        Text(verbatim: shortcutTitle(shortcut)).tag(Optional(shortcut.id))
                    }
                }.disabled(shortcuts.isEmpty)
                Button { lookup = .shortcuts } label: { Image(systemName: "arrow.clockwise") }
                    .help(String(localized: "Retry")).disabled(lookup != nil)
            }
        }
    }

    private func shortcutTitle(_ shortcut: CustomAction.Shortcut) -> String {
        guard repeatedNames.contains(shortcut.name) else { return shortcut.name }
        return shortcut.name + " · " + shortcut.id.uuidString.prefix(8)
    }

    private func path(_ value: String) -> some View {
        let displayed = CustomAction.displayPath(value)
        return Text(verbatim: displayed).font(.system(.callout, design: .monospaced))
            .lineLimit(1).truncationMode(.middle).help(displayed)
    }

    private func warning(_ text: String) -> some View {
        Label { Text(verbatim: text).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "exclamationmark.triangle") }
            .font(.callout)
    }

    private func resolve(_ request: Lookup) async {
        guard !Task.isCancelled, lookup == request else { return }
        problem = nil
        do {
            switch request {
            case .tool(let url):
                let tool = try await targets.inspect(url)
                guard !Task.isCancelled, lookup == request, draft.kind == .tool else { return }
                draft.tool = tool
            case .shortcuts:
                let found = try await targets.shortcuts()
                guard !Task.isCancelled, lookup == request, draft.kind == .shortcut else { return }
                var names = Set<String>()
                repeatedNames = Set(found.compactMap { names.insert($0.name).inserted ? nil : $0.name })
                shortcuts = found
                let previousID = draft.shortcut?.id
                draft.shortcut = found.first { $0.id == previousID }
                if found.isEmpty || (previousID != nil && draft.shortcut == nil) { problem = ActionError.shortcut.localizedDescription }
            }
        } catch {
            guard !Task.isCancelled, lookup == request else { return }
            if request == .shortcuts {
                shortcuts = []
                repeatedNames = []
                draft.shortcut = nil
            }
            problem = error.localizedDescription
        }
        if !Task.isCancelled, lookup == request { lookup = nil }
    }

    private func commit(_ action: CustomAction) async {
        do {
            try await save(action)
            guard !Task.isCancelled else { return }
            dismiss()
        } catch {
            guard !Task.isCancelled else { return }
            saving = nil
            problem = error.localizedDescription
        }
    }
}
