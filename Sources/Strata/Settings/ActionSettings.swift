import SwiftUI
import StrataActions
import StrataTheme

struct ActionSettings: View {
    private struct Editing: Identifiable {
        let catalog: ActionCatalog
        let draft: ActionDraft
        var id: UUID { draft.id }
    }

    private struct Removal: Identifiable {
        let catalog: ActionCatalog
        let action: CustomAction
        var id: UUID { action.id }
    }

    @ObservedObject var store: CustomActionStore
    let preferences: Prefs
    @State private var selection: UUID?
    @State private var editing: Editing?
    @State private var removing: Removal?
    @State private var retry = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            actions.settingAnchor(.customActions)
            confirmation
        }
    }

    private var confirmation: some View {
        VStack(alignment: .leading, spacing: 8) {
            PrefToggle(title: "Ask before running custom actions", caption: nil,
                       get: { preferences.confirmCustomActions }, set: { preferences.confirmCustomActions = $0 },
                       updates: preferences.notifications.publisher(for: .confirmCustomActionsChanged, object: preferences))
                .toggleStyle(.switch)
                .settingAnchor(.confirmCustomActions)
            Text(String(localized: "Strata Files can’t undo changes made by custom actions."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding([.horizontal, .bottom], 20)
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(String(localized: "Custom Actions")).font(.headline)
            Text(String(localized: "Add scripts, tools, and shortcuts to the context menu for matching files and folders."))
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let catalog = store.catalog {
                list(catalog)
                controls(catalog)
                if let problem = store.problem { Text(verbatim: problem) }
            } else if let problem = store.problem {
                Text(verbatim: problem)
                Button(String(localized: "Retry")) { retry = UUID() }
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 128)
            }
        }
        .padding(20)
        .disabled(store.busy)
        .task(id: retry) { if store.catalog == nil { await store.reload() } }
        .sheet(item: $editing) { edit in
            ActionEditor(draft: edit.draft, actions: edit.catalog.actions, targets: store.targets) { action in
                var actions = edit.catalog.actions
                if edit.draft.isNew {
                    actions.append(action)
                } else {
                    guard let index = actions.firstIndex(where: { $0.id == edit.id }) else { throw ActionError.storage }
                    actions[index] = action
                }
                try await store.save(actions, replacing: edit.catalog)
                try Task.checkCancellation()
                selection = action.id
            }
        }
        .alert(item: $removing) { request in
            Alert(title: Text(String(localized: "Remove “\(request.action.name)”?")),
                  message: Text(String(localized: "The original tool or shortcut will be kept.")),
                  primaryButton: .destructive(Text(String(localized: "Remove"))) {
                      store.apply(request.catalog.actions.filter { $0.id != request.id }, replacing: request.catalog)
                  }, secondaryButton: .cancel())
        }
    }

    private func list(_ catalog: ActionCatalog) -> some View {
        List(selection: $selection) {
            ForEach(catalog.actions) { action in
                HStack(spacing: 10) {
                    Image(systemName: action.icon).font(.title3).frame(width: 26).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: action.name).fontWeight(.medium)
                        Text(verbatim: summary(action))
                            .font(.callout).foregroundStyle(.secondary)
                    }.lineLimit(1).truncationMode(.middle).help(action.target.label)
                    Spacer()
                    Toggle(String(localized: "Enabled"), isOn: Binding(
                        get: { action.enabled },
                        set: { enabled in
                            var actions = catalog.actions
                            guard let index = actions.firstIndex(where: { $0.id == action.id }) else { return }
                            actions[index].enabled = enabled
                            store.apply(actions, replacing: catalog)
                        }
                    )).toggleStyle(.switch).controlSize(.small).labelsHidden()
                        .accessibilityLabel(Text(verbatim: action.name))
                }
                .padding(.vertical, 5)
                .tag(action.id)
            }
        }
        .listStyle(.bordered)
        .frame(height: 256)
        .overlay {
            if catalog.actions.isEmpty {
                ContentUnavailableView(String(localized: "No Actions"), systemImage: "play.circle")
                    .allowsHitTesting(false)
            }
        }
        .contextMenu(forSelectionType: UUID.self) { _ in } primaryAction: { ids in
            if let action = catalog.actions.first(where: { ids.contains($0.id) }) {
                editing = Editing(catalog: catalog, draft: ActionDraft(action))
            }
        }
    }

    private func summary(_ action: CustomAction) -> String {
        var fields = [action.scope.title]
        if !action.extensions.isEmpty { fields.append(action.extensionList) }
        switch action.target {
        case .tool: fields.append(action.target.label)
        case .shortcut(let shortcut):
            fields.append(String(localized: "Shortcut"))
            if shortcut.name != action.name { fields.append(shortcut.name) }
        }
        return fields.joined(separator: " · ")
    }

    private func controls(_ catalog: ActionCatalog) -> some View {
        let actions = catalog.actions
        let index = actions.firstIndex { $0.id == selection }
        let selected = index.map { actions[$0] }
        let full = actions.count >= CustomAction.maximumActions
        return HStack(spacing: 8) {
            Button { editing = Editing(catalog: catalog, draft: ActionDraft()) } label: {
                Label(String(localized: "New Action"), systemImage: "plus")
            }.disabled(full)
            button("pencil", String(localized: "Edit")) {
                editing = Editing(catalog: catalog, draft: ActionDraft(selected))
            }.disabled(selected == nil)
            button("doc.on.doc", String(localized: "Duplicate")) {
                editing = Editing(catalog: catalog, draft: ActionDraft(selected, duplicate: true))
            }.disabled(selected == nil || full)
            button("minus", String(localized: "Remove")) {
                if let selected { removing = Removal(catalog: catalog, action: selected) }
            }.disabled(selected == nil)
            Spacer()
            if store.busy { ProgressView().controlSize(.small) }
            button("arrow.up", String(localized: "Move Up")) { move(index, by: -1, in: catalog) }
                .disabled(index == nil || index == actions.indices.first)
            button("arrow.down", String(localized: "Move Down")) { move(index, by: 1, in: catalog) }
                .disabled(index == nil || index == actions.indices.last)
        }
    }

    private func button(_ symbol: String, _ label: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) { Image(systemName: symbol).frame(width: 17, height: 16) }
            .help(label).accessibilityLabel(label)
    }

    private func move(_ index: Int?, by offset: Int, in catalog: ActionCatalog) {
        var actions = catalog.actions
        guard let index, actions.indices.contains(index), actions.indices.contains(index + offset) else { return }
        actions.swapAt(index, index + offset)
        store.apply(actions, replacing: catalog)
    }
}
