import AppKit

/// Right-click: folders and volumes open in a new tab, copy their path or eject; frequent folders and saved searches can
/// be removed.
extension SidebarViewController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        let keyboardMenu = outline.clickedRow < 0 && outline.window?.currentEvent?.type == .keyDown
        let row = keyboardMenu ? outline.selectedRow : outline.clickedRow
        updateMenu(menu, for: outline.item(atRow: row))
    }

    func updateMenu(_ menu: NSMenu, for row: Any?) {
        menu.removeAllItems()
        defer { addHiddenItems(to: menu) }
        if let section = row as? SidebarSection {
            addSectionActions(section, to: menu)
            return
        }
        guard let item = row as? SidebarItem else { return }
        addItemActions(item, to: menu)
        if let key = item.hideKey {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            let hide = menu.addItem(withTitle: String(localized: "Hide “\(item.title)”"), action: #selector(hideItem(_:)), keyEquivalent: "")
            hide.target = self
            hide.representedObject = Hidden.item(key)
        }
        // Headers are unselectable. The selected child's menu also gives keyboard users access to its section.
        guard let section = outline.parent(forItem: item) as? SidebarSection else { return }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        let submenu = NSMenu(title: section.title)
        addSectionActions(section, to: submenu)
        menu.addItem(withTitle: section.title, action: nil, keyEquivalent: "").submenu = submenu
    }

    /// The stable identity captured when a visibility menu item is built.
    private enum Hidden {
        case item(String)
        case section(String)
    }

    private func addSectionActions(_ section: SidebarSection, to menu: NSMenu) {
        addSectionMoves(section, to: menu)
        menu.addItem(.separator())
        let hide = menu.addItem(withTitle: String(localized: "Hide “\(section.title)”"), action: #selector(hideSection(_:)), keyEquivalent: "")
        hide.target = self
        hide.representedObject = Hidden.section(section.id)
    }

    /// What you hid, still there to show again: from any menu of the sidebar, its empty space included.
    private func addHiddenItems(to menu: NSMenu) {
        let rows = layout.hiddenRows, sections = layout.hiddenSections
        guard !rows.isEmpty || !sections.isEmpty else { return }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        let submenu = NSMenu(title: String(localized: "Hidden in Sidebar"))
        func addShow(_ title: String, _ hidden: Hidden) {
            let show = submenu.addItem(withTitle: String(localized: "Show “\(title)”"), action: #selector(showHidden(_:)), keyEquivalent: "")
            show.target = self
            show.representedObject = hidden
        }
        let names = Dictionary(grouping: rows.map(\.title) + sections.map(\.title), by: { $0 })
        for row in rows {
            guard let key = row.hideKey else { continue }
            let ambiguous = (names[row.title]?.count ?? 0) > 1
            addShow(ambiguous ? row.url?.path ?? row.title : row.title, .item(key))
        }
        for section in sections { addShow(section.title, .section(section.id)) }
        menu.addItem(withTitle: submenu.title, action: nil, keyEquivalent: "").submenu = submenu
    }

    @objc private func hideSection(_ sender: NSMenuItem) {
        guard case .section(let id)? = sender.representedObject as? Hidden else { return }
        preferences.hiddenSidebarSections.insert(id)
    }

    @objc private func hideItem(_ sender: NSMenuItem) {
        guard case .item(let key)? = sender.representedObject as? Hidden else { return }
        preferences.hiddenSidebarItems.insert(key)
    }

    @objc private func showHidden(_ sender: NSMenuItem) {
        switch sender.representedObject as? Hidden {
        case .item(let key)?: preferences.hiddenSidebarItems.remove(key)
        case .section(let id)?: preferences.hiddenSidebarSections.remove(id)
        case nil: break
        }
    }

    private func addItemActions(_ item: SidebarItem, to menu: NSMenu) {
        if case .containers = item.target { return }
        if case .workspace(let name) = item.target {
            addWorkspaceItems(name, to: menu)
            return
        }
        if case .server(let id) = item.target, let server = services.remote.servers.server(id: id) {
            addConnectionItems(.server(server), to: menu)
            return
        }
        if case .share(let share) = item.target {
            addConnectionItems(.share(share), to: menu)
            guard item.url != nil else { return }
            menu.addItem(.separator())
        }
        if let name = item.tagName {
            let remove = NSMenuItem(title: String(localized: "Remove “\(item.title)” from Sidebar"), action: #selector(forgetTag(_:)), keyEquivalent: "")
            remove.target = self
            remove.representedObject = name
            menu.addItem(remove)
            return
        }
        if case .search(let search) = item.target {
            let remove = NSMenuItem(title: String(localized: "Remove “\(search.name)”", comment: "Sidebar menu: remove a saved search"), action: #selector(removeSearch(_:)), keyEquivalent: "")
            remove.target = self
            remove.representedObject = SavedSearchBox(search: search)
            menu.addItem(remove)
            return
        }
        guard let folder = item.folder else { return }
        let add = { (title: String.LocalizationValue, action: Selector) in
            let entry = NSMenuItem(title: String(localized: title), action: action, keyEquivalent: "")
            entry.target = self
            entry.representedObject = folder
            menu.addItem(entry)
        }
        if Trash.isTrash(folder.url) {
            add("Open in New Tab", #selector(openInNewTab(_:)))
            menu.addItem(.separator())
            let empty = NSMenuItem(title: String(localized: "Empty Trash…"), action: #selector(AppDelegate.emptyTrash(_:)), keyEquivalent: "")
            menu.addItem(empty)
            return
        }
        add("Open in New Tab", #selector(openInNewTab(_:)))
        add("Copy Path", #selector(copyItemPath(_:)))
        if isFavorite(item) {
            menu.addItem(.separator())
            add("Remove from Sidebar", #selector(removeFavorite(_:)))
        } else if canAddToFavorites(item) {
            menu.addItem(.separator())
            add("Add to Favorites", #selector(addFavorite(_:)))
        }
        if isFrequent(item) {
            add("Remove from Frequent", #selector(removeFrequent(_:)))
        }
        if item.isEjectable {
            menu.addItem(.separator())
            add("Eject “\(item.title)”", #selector(ejectItem(_:)))
        }
    }

    private struct SectionMove {
        enum Direction { case up, down }
        let id: String
        let direction: Direction

        func order(in layout: SidebarSectionLayout) -> [String]? {
            guard let index = layout.visible.firstIndex(where: { $0.id == id }) else { return nil }
            return layout.moving(id, toGap: direction == .up ? index - 1 : index + 2)
        }
    }

    private func addSectionMoves(_ section: SidebarSection, to menu: NSMenu) {
        func add(_ title: String, _ direction: SectionMove.Direction) {
            let item = menu.addItem(withTitle: title, action: #selector(moveSection(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = SectionMove(id: section.id, direction: direction)
        }
        add(String(localized: "Move Section Up", comment: "Sidebar menu: move this section above the previous one"), .up)
        add(String(localized: "Move Section Down", comment: "Sidebar menu: move this section below the next one"), .down)
    }

    @objc private func moveSection(_ sender: NSMenuItem) {
        guard let move = sender.representedObject as? SectionMove, let order = move.order(in: layout) else { return }
        preferences.sidebarSectionOrder = order
    }

    /// Disconnect (while connected), edit, copy its address, remove.
    func addConnectionItems(_ connection: SavedConnection, to menu: NSMenu) {
        func entry(_ title: String, _ action: Selector) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = connection
            menu.addItem(item)
        }
        if let server = connection.server, services.remote.status.connected.contains(server.id) {
            entry(String(localized: "Disconnect", comment: "Button: end the connection to the server"), #selector(disconnectServer(_:)))
            menu.addItem(.separator())
        }
        entry(String(localized: "Edit…", comment: "Sidebar menu: change a saved server's settings"), #selector(editServer(_:)))
        entry(String(localized: "Copy Address", comment: "Sidebar menu: copy a server's address"), #selector(copyServerAddress(_:)))
        menu.addItem(.separator())
        entry(String(localized: "Remove “\(connection.name)”…", comment: "Sidebar menu: forget a saved server"), #selector(removeServer(_:)))
    }

    private var windowController: BrowserWindowController? { view.window?.windowController as? BrowserWindowController }

    private func currentConnection(_ item: NSMenuItem) -> SavedConnection? {
        guard let connection = item.representedObject as? SavedConnection, connection.isCurrent(in: services.remote) else { return nil }
        return connection
    }

    @objc private func disconnectServer(_ sender: NSMenuItem) {
        guard let server = currentConnection(sender)?.server else { return }
        windowController?.disconnectServer(server)
    }

    @objc private func editServer(_ sender: NSMenuItem) {
        guard let connection = currentConnection(sender) else { return }
        windowController?.editConnection(connection)
    }

    @objc private func copyServerAddress(_ sender: NSMenuItem) {
        guard let connection = currentConnection(sender) else { return }
        services.clipboard.copyText(connection.address)
    }

    @objc private func removeServer(_ sender: NSMenuItem) {
        guard let connection = currentConnection(sender), let window = view.window else { return }
        ConnectionsController.confirmRemoval(of: connection, in: window, remote: services.remote)
    }

    /// Open, save this window into it (only the window it belongs to), rename or delete.
    private func addWorkspaceItems(_ name: String, to menu: NSMenu) {
        func entry(_ title: String, _ action: Selector) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = name
            menu.addItem(item)
        }
        entry(String(localized: "Open", comment: "Sidebar menu: open the saved workspace"), #selector(openWorkspace(_:)))
        menu.addItem(.separator())
        if (view.window?.windowController as? BrowserWindowController)?.groupWorkspaceName == name {
            entry(String(localized: "Update with This Window", comment: "Sidebar menu: save this window's tabs and panes into the workspace"),
                  #selector(updateWorkspace(_:)))
        }
        entry(String(localized: "Rename…"), #selector(renameWorkspace(_:)))
        menu.addItem(.separator())
        entry(String(localized: "Delete Workspace"), #selector(deleteWorkspace(_:)))
    }

    @objc private func openWorkspace(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String, let workspace = services.workspaces.named(name) else { return }
        services.workspaces.open(workspace, from: view.window)
    }

    @objc private func updateWorkspace(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String, let window = view.window else { return }
        services.workspaces.update(name, from: window)
    }

    @objc private func renameWorkspace(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        services.workspaces.askToRename(name, in: view.window)
    }

    @objc private func deleteWorkspace(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        services.workspaces.confirmDelete(name, in: view.window)
    }

    @objc private func forgetTag(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        services.tags.forget(name)
    }

    @objc private func openInNewTab(_ sender: NSMenuItem) {
        guard let url = currentFolder(sender.representedObject as? SidebarFolder) else { return }
        onOpenInNewTab?(url)
    }

    @objc private func copyItemPath(_ sender: NSMenuItem) {
        guard let url = currentFolder(sender.representedObject as? SidebarFolder) else { return }
        services.clipboard.pasteboard.clearContents()
        services.clipboard.pasteboard.setString(url.path, forType: .string)
    }

    @objc private func removeFavorite(_ sender: NSMenuItem) {
        guard let url = currentFolder(sender.representedObject as? SidebarFolder) else { return }
        Places.removeFavorite(url, preferences: preferences, checks: services.places)
    }

    @objc private func addFavorite(_ sender: NSMenuItem) {
        guard let url = currentFolder(sender.representedObject as? SidebarFolder) else { return }
        addFavorites([url], at: nil)
    }

    @objc func removeFrequent(_ sender: NSMenuItem) {
        guard let url = currentFolder(sender.representedObject as? SidebarFolder) else { return }
        services.visits.forget(url)
        reload()
    }

    @objc private func ejectItem(_ sender: NSMenuItem) {
        guard let url = currentFolder(sender.representedObject as? SidebarFolder) else { return }
        eject(url)
    }
}

extension SidebarViewController: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if let connection = item.representedObject as? SavedConnection { return connection.isCurrent(in: services.remote) }
        if item.action == #selector(moveSection(_:)) {
            return (item.representedObject as? SectionMove)?.order(in: layout) != nil
        }
        guard let folder = item.representedObject as? SidebarFolder else { return true }
        guard let url = currentFolder(folder) else { return false }
        return item.action != #selector(ejectItem(_:)) || !services.volumeEjector.isEjecting(url)
    }
}
