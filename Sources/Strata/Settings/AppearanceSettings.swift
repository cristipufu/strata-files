import SwiftUI

/// Settings ▸ Appearance: color themes, light or dark, row spacing and the size of file names.
struct AppearanceSettings: View {
    @ObservedObject var themes: ThemeChoices
    private let preferences: Prefs
    @State private var theme: Int
    @State private var density: Int
    @State private var size: Double
    @State private var alternatingRows: Bool
    @State private var previews: Bool
    @State private var cloudRoots: Bool
    @State private var showsDiskSpace: Bool
    @State private var separatesDevices: Bool

    init(themes: ThemeChoices, preferences: Prefs) {
        self.themes = themes
        self.preferences = preferences
        _theme = State(initialValue: preferences.theme)
        _density = State(initialValue: preferences.density)
        _size = State(initialValue: preferences.nameTextSize)
        _alternatingRows = State(initialValue: preferences.alternatingRows)
        _previews = State(initialValue: preferences.showIconPreviews)
        _cloudRoots = State(initialValue: preferences.cloudRootCrumbs)
        _showsDiskSpace = State(initialValue: preferences.sidebarShowsDiskSpace)
        _separatesDevices = State(initialValue: preferences.sidebarSeparatesDevices)
    }

    var body: some View {
        Form {
            Section("Theme") {
                Picker("Appearance", selection: Binding(get: { theme }, set: { theme = $0; preferences.theme = $0 })) {
                    Text("Match the System").tag(0)
                    Text("Light").tag(1)
                    Text("Dark").tag(2)
                }
                .pickerStyle(.radioGroup).settingAnchor(.appearance)
                VStack(alignment: .leading, spacing: 10) {
                    Text("Color theme", comment: "Settings ▸ Appearance: the browser’s color palette").settingAnchor(.colorTheme)
                    LazyVGrid(columns: Array(repeating: SwiftUI.GridItem(.flexible()), count: 3), spacing: 12) {
                        ForEach(themes.palettes, id: \.rawValue) { palette in
                            Button {
                                themes.choose(palette)
                            } label: {
                                ThemePreview(palette: palette, selected: themes.chosen.palette == palette, options: themes.chosen)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(palette.title)
                            .accessibilityAddTraits(themes.chosen.palette == palette ? .isSelected : [])
                        }
                    }
                }
                .padding(.vertical, 6)
                Picker("Window tint", selection: Binding(get: { themes.chosen.tintsWindow }, set: { themes.tintWindow($0) })) {
                    Text("Off", comment: "Window tint setting").tag(false)
                    Text("On").tag(true)
                }
                .pickerStyle(.segmented)
                .disabled(themes.chosen.palette == .system).settingAnchor(.windowTint)
            }
            Section("Files") {
                Picker("Density", selection: Binding(get: { density }, set: { density = $0; preferences.density = $0 })) {
                    Text("Compact").tag(0)
                    Text("Regular").tag(1)
                    Text("Spacious").tag(2)
                }
                .pickerStyle(.segmented).settingAnchor(.density)
                HStack {
                    Text("Text size")
                    Slider(value: Binding(get: { size }, set: { size = $0.rounded(); preferences.nameTextSize = $0.rounded() }), in: Prefs.nameTextSizes, step: 1) {
                        Text("Text size")
                    } minimumValueLabel: {
                        Text(verbatim: "A").font(.system(size: 10))
                    } maximumValueLabel: {
                        Text(verbatim: "A").font(.system(size: 16))
                    }
                    // The row has its own label; the slider's is for VoiceOver only.
                    .labelsHidden()
                    Text("\(Int(size)) pt").monospacedDigit().foregroundStyle(.secondary).frame(width: 40, alignment: .trailing)
                }.settingAnchor(.textSize)
                Text("Quarterly Report.pdf", comment: "Settings ▸ Appearance: a sample file name showing the text size")
                    .font(.system(size: size))
                    .padding(.vertical, [2.0, 5.0, 9.0][min(max(density, 0), 2)])
                    .accessibilityLabel("Preview of a file name at this size")
                Toggle("Alternating row colors", isOn: Binding(get: { alternatingRows }, set: { alternatingRows = $0; preferences.alternatingRows = $0 })).settingAnchor(.alternatingRows)
                Toggle(isOn: Binding(get: { previews }, set: { previews = $0; preferences.showIconPreviews = $0 })) {
                    Text("Show icon previews")
                    Text("Pictures, documents and movies show a thumbnail of their contents in place of their icon.")
                }.settingAnchor(.iconPreviews)
                Text("Applies to the list, columns and icons in every window.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Folders") {
                Toggle(isOn: Binding(get: { cloudRoots }, set: { cloudRoots = $0; preferences.cloudRootCrumbs = $0 })) {
                    Text("Show cloud folders as their own place")
                    Text("Dropbox, iCloud Drive and other synced folders start the path bar with their own tinted crumb, in place of Home › Library › CloudStorage.")
                }.settingAnchor(.cloudRootCrumbs)
            }
            Section("Sidebar") {
                Toggle(isOn: Binding(get: { separatesDevices }, set: { separatesDevices = $0; preferences.sidebarSeparatesDevices = $0 })) {
                    Text("Devices in their own section")
                    Text("Lists disks in a Devices section above Locations, which keeps cloud folders, Containers and the Trash.")
                }.settingAnchor(.separateDevices)
                Toggle("Show free space beside disks", isOn: Binding(get: { showsDiskSpace }, set: {
                    showsDiskSpace = $0
                    preferences.sidebarShowsDiskSpace = $0
                })).settingAnchor(.sidebarDiskSpace)
            }
        }
        .formStyle(.grouped)
        .modifier(ThemedFormBackground())
        // ⌘+ / ⌘− in the list change the size while this is open.
        .onReceive(preferences.notifications.publisher(for: .appearanceChanged)) { _ in
            if size != preferences.nameTextSize { size = preferences.nameTextSize }
            if theme != preferences.theme { theme = preferences.theme }
            density = preferences.density
            previews = preferences.showIconPreviews
        }
        .onReceive(preferences.notifications.publisher(for: .cloudRootCrumbsChanged, object: preferences)) { _ in cloudRoots = preferences.cloudRootCrumbs }
        .onReceive(preferences.notifications.publisher(for: .sidebarDiskSpaceChanged, object: preferences)) { _ in showsDiskSpace = preferences.sidebarShowsDiskSpace }
        .onReceive(preferences.notifications.publisher(for: .sidebarDevicesChanged, object: preferences)) { _ in separatesDevices = preferences.sidebarSeparatesDevices }
        .onReceive(preferences.notifications.publisher(for: .alternatingRowsChanged, object: preferences)) { _ in alternatingRows = preferences.alternatingRows }
    }
}

/// A miniature native window shows the palette without touching any files or thumbnails.
struct ThemePreview: View {
    let palette: ColorTheme
    let selected: Bool
    let options: ColorThemeOptions
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var appearance: NSAppearance {
        let dark = colorScheme == .dark
        return NSAppearance(named: contrast == .increased
                            ? (dark ? .accessibilityHighContrastDarkAqua : .accessibilityHighContrastAqua)
                            : (dark ? .darkAqua : .aqua)) ?? .currentDrawing()
    }

    var body: some View {
        let chosen = previewOptions
        let chrome = surface(.chrome), sidebar = surface(.sidebar), inspector = surface(.inspector), content = surface(.content)
        let accent = Color(nsColor: chosen.accentColor(highContrast: contrast == .increased))
        VStack(spacing: 6) {
            VStack(spacing: 0) {
                HStack(spacing: 3) {
                    ForEach(0..<3) { _ in Circle().fill(.secondary.opacity(0.35)).frame(width: 4, height: 4) }
                    Spacer()
                }
                .padding(7)
                .background(Color(nsColor: .windowBackgroundColor).overlay(chrome))
                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(0..<3) { index in
                            RoundedRectangle(cornerRadius: 2)
                                .fill(index == 0 ? accent.opacity(0.25) : .secondary.opacity(0.15))
                                .frame(height: 4)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(6)
                    .frame(width: 34)
                    .background(Color(nsColor: .windowBackgroundColor).overlay(sidebar))
                    VStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color(nsColor: chosen.selectionColor(highContrast: contrast == .increased))).frame(height: 7)
                        ForEach(0..<2) { _ in
                            RoundedRectangle(cornerRadius: 2).fill(.secondary.opacity(0.15)).frame(height: 4)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(7)
                    .frame(maxWidth: .infinity)
                    .background(content)
                    VStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 2).fill(.secondary.opacity(0.2)).frame(height: 12)
                        ForEach(0..<2) { _ in RoundedRectangle(cornerRadius: 1).fill(.secondary.opacity(0.15)).frame(height: 3) }
                        Spacer(minLength: 0)
                    }
                    .padding(5)
                    .frame(width: 27)
                    .background(Color(nsColor: .windowBackgroundColor).overlay(inspector))
                }
                .frame(height: 46)
                Rectangle().fill(chrome).frame(height: 7)
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? accent : .secondary.opacity(0.3),
                                                                  lineWidth: selected ? 2 : 1))
            HStack(spacing: 4) {
                Text(palette.title)
                if selected { Image(systemName: "checkmark.circle.fill").foregroundStyle(accent) }
            }
            .font(.caption)
            .foregroundStyle(.primary)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
    }

    private var previewOptions: ColorThemeOptions {
        var chosen = options
        chosen.palette = palette
        return chosen
    }

    private func surface(_ role: ThemeSurfaceRole) -> Color {
        Color(nsColor: previewOptions.surfaceColor(in: appearance, reduceTransparency: reduceTransparency,
                                                   highContrast: contrast == .increased, role: role))
    }
}
