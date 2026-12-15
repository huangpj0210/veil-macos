import SwiftProtobuf
import SwiftUI
import VeilProtocol
import VeilUI

/// Floating or top bar for in-page text search (`⌘F`) inside `BrowserPanel` (BRW-01).
struct BrowserFindBar: View {
    @Binding var query: String
    @Binding var matchCase: Bool
    var onFind: (Bool) -> Void
    var onClose: () -> Void

    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5))
                .foregroundStyle(VeilTheme.secondaryText)

            TextField(text: $query, prompt: Text("browser.find.placeholder")) { EmptyView() }
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.primaryText)
                .focused($focused)
                .frame(minWidth: 140)
                .onSubmit { onFind(true) }
                .onExitCommand(perform: onClose)
                .onChange(of: query) { _, newValue in
                    if newValue.isEmpty {
                        onFind(true)
                    }
                }

            Toggle(isOn: $matchCase) {
                Text("browser.find.case")
                    .font(.system(size: 11, weight: .medium))
            }
            .toggleStyle(.button)
            .controlSize(.small)
            .help(Text("browser.find.case.help"))

            Button {
                onFind(false)
            } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.borderless)
            .disabled(query.isEmpty)
            .help(Text("browser.find.prev"))
            .accessibilityLabel(Text("browser.find.prev"))

            Button {
                onFind(true)
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.borderless)
            .disabled(query.isEmpty)
            .help(Text("browser.find.next"))
            .accessibilityLabel(Text("browser.find.next"))

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.borderless)
            .help(Text("browser.find.close"))
            .accessibilityLabel(Text("browser.find.close"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(VeilTheme.surface.opacity(0.9))
        .overlay(alignment: .bottom) {
            Rectangle().fill(VeilTheme.separator).frame(height: 1)
        }
        .onAppear { focused = true }
    }
}

/// Popover for responsive viewport presets, zoom, touch emulation, color scheme, reduced motion,
/// timezone, and locale overrides (BRW-01, BRW-03).
struct BrowserViewportEmulationPopover: View {
    let page: VPBrowserPage
    let onApply: (VPSurfaceConfigureRequest) -> Void

    @State private var widthText: String
    @State private var heightText: String
    @State private var scaleValue: Double
    @State private var zoomLevel: Double
    @State private var colorScheme: String
    @State private var touchEmulation: Bool
    @State private var reducedMotion: Bool
    @State private var timezoneID: String
    @State private var locale: String

    init(page: VPBrowserPage, onApply: @escaping (VPSurfaceConfigureRequest) -> Void) {
        self.page = page
        self.onApply = onApply
        _widthText = State(initialValue: page.viewportOverrideWidth > 0 ? "\(page.viewportOverrideWidth)" : "")
        _heightText = State(initialValue: page.viewportOverrideHeight > 0 ? "\(page.viewportOverrideHeight)" : "")
        _scaleValue = State(initialValue: 2.0)
        _zoomLevel = State(initialValue: 0)
        _colorScheme = State(initialValue: "system")
        _touchEmulation = State(initialValue: false)
        _reducedMotion = State(initialValue: false)
        _timezoneID = State(initialValue: "")
        _locale = State(initialValue: "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("browser.emulation.title")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)

            HStack(spacing: 6) {
                Button("browser.emulation.preset.fill") {
                    widthText = ""
                    heightText = ""
                    applyPreset(width: 0, height: 0, scale: 0)
                }
                .buttonStyle(SecondaryCapsuleStyle())

                Button("browser.emulation.preset.mobile") {
                    widthText = "390"
                    heightText = "844"
                    scaleValue = 3
                    applyPreset(width: 390, height: 844, scale: 3)
                }
                .buttonStyle(SecondaryCapsuleStyle())

                Button("browser.emulation.preset.tablet") {
                    widthText = "820"
                    heightText = "1180"
                    scaleValue = 2
                    applyPreset(width: 820, height: 1180, scale: 2)
                }
                .buttonStyle(SecondaryCapsuleStyle())
            }

            HStack(spacing: 6) {
                TextField(text: $widthText, prompt: Text("browser.emulation.width")) { EmptyView() }
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 72)
                Text(verbatim: "×")
                    .foregroundStyle(VeilTheme.secondaryText)
                TextField(text: $heightText, prompt: Text("browser.emulation.height")) { EmptyView() }
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 72)
                Button {
                    let prevW = widthText
                    widthText = heightText
                    heightText = prevW
                    if let w = UInt32(widthText), let h = UInt32(heightText), w >= 320, h >= 240 {
                        applyPreset(width: w, height: h, scale: scaleValue)
                    }
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 11.5))
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .help(Text("browser.emulation.rotate"))
                .accessibilityLabel(Text("browser.emulation.rotate"))
            }

            HStack {
                Text("browser.emulation.zoom")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                Spacer()
                HStack(spacing: 4) {
                    Button {
                        zoomLevel = max(-3, zoomLevel - 0.5)
                        applyCurrent()
                    } label: {
                        Image(systemName: "minus")
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .accessibilityLabel(Text("browser.zoom.out"))

                    Button {
                        zoomLevel = 0
                        applyCurrent()
                    } label: {
                        Text(verbatim: "\(Int((pow(1.2, zoomLevel) * 100).rounded()))%")
                            .font(.system(size: 11.5).monospacedDigit())
                            .frame(minWidth: 42)
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .help(Text("browser.zoom.reset"))

                    Button {
                        zoomLevel = min(4, zoomLevel + 0.5)
                        applyCurrent()
                    } label: {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .accessibilityLabel(Text("browser.zoom.in"))
                }
            }

            Picker("browser.emulation.color_scheme", selection: $colorScheme) {
                Text("browser.emulation.system").tag("system")
                Text("browser.emulation.light").tag("light")
                Text("browser.emulation.dark").tag("dark")
            }
            .pickerStyle(.segmented)
            .onChange(of: colorScheme) { _, _ in applyCurrent() }

            Toggle("browser.emulation.touch", isOn: $touchEmulation)
                .font(.system(size: 12))
                .onChange(of: touchEmulation) { _, _ in applyCurrent() }

            Toggle("browser.emulation.reduced_motion", isOn: $reducedMotion)
                .font(.system(size: 12))
                .onChange(of: reducedMotion) { _, _ in applyCurrent() }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("browser.emulation.timezone")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .frame(width: 66, alignment: .leading)
                    TextField(text: $timezoneID, prompt: Text("browser.emulation.system")) { EmptyView() }
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5))
                }
                HStack(spacing: 6) {
                    Text("browser.emulation.locale")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .frame(width: 66, alignment: .leading)
                    TextField(text: $locale, prompt: Text("browser.emulation.system")) { EmptyView() }
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5))
                }
            }

            HStack {
                Button("browser.emulation.reset") {
                    widthText = ""
                    heightText = ""
                    zoomLevel = 0
                    colorScheme = "system"
                    touchEmulation = false
                    reducedMotion = false
                    timezoneID = ""
                    locale = ""
                    applyPreset(width: 0, height: 0, scale: 0)
                }
                .buttonStyle(SecondaryCapsuleStyle())

                Spacer()

                Button("browser.emulation.apply") {
                    applyCurrent()
                }
                .buttonStyle(PrimaryCapsuleStyle())
            }
        }
        .padding(14)
        .frame(width: 300)
    }

    private func applyPreset(width: UInt32, height: UInt32, scale: Double) {
        onApply(VPSurfaceConfigureRequest.with {
            $0.surfaceID = page.surfaceID
            $0.width = width
            $0.height = height
            $0.scale = scale
            $0.zoom = zoomLevel
            $0.hasZoom_p = true
            $0.colorScheme = colorScheme
            $0.touchEmulation = touchEmulation
            $0.hasTouchEmulation_p = true
            $0.timezoneID = timezoneID.trimmingCharacters(in: .whitespacesAndNewlines)
            $0.locale = locale.trimmingCharacters(in: .whitespacesAndNewlines)
            $0.reducedMotion = reducedMotion
            $0.hasReducedMotion_p = true
        })
    }

    private func applyCurrent() {
        let w = UInt32(widthText.trimmingCharacters(in: .whitespaces)) ?? 0
        let h = UInt32(heightText.trimmingCharacters(in: .whitespaces)) ?? 0
        applyPreset(
            width: w >= 320 && h >= 240 ? w : 0,
            height: w >= 320 && h >= 240 ? h : 0,
            scale: w >= 320 && h >= 240 ? scaleValue : 0
        )
    }
}

/// Profile creation modal / sheet helper shared between `BrowserPanel` and `SettingsBrowserSection` (BRW-06).
struct BrowserNewProfileSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    let onCreate: (String) -> Void

    private var sanitized: String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "default", !trimmed.hasPrefix("ephemeral"),
              trimmed.count <= 48,
              trimmed.unicodeScalars.allSatisfy({
                  CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
              }) else {
            return nil
        }
        return trimmed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("browser.profile.new.title")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)

            Text("browser.profile.new.desc")
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.secondaryText)

            TextField(text: $name, prompt: Text("browser.profile.new.placeholder")) { EmptyView() }
                .textFieldStyle(.roundedBorder)
                .onSubmit { submit() }

            HStack {
                Spacer()
                Button("action.cancel") { dismiss() }
                    .buttonStyle(SecondaryCapsuleStyle())
                Button("browser.profile.new.create") { submit() }
                    .buttonStyle(PrimaryCapsuleStyle())
                    .disabled(sanitized == nil)
            }
        }
        .padding(18)
        .frame(width: 340)
    }

    private func submit() {
        guard let sanitized else { return }
        onCreate(sanitized)
        dismiss()
    }
}

/// Keyboard shortcuts scoped to an active browser tab (BRW-01).
struct BrowserShortcutLayer: View {
    let onFind: () -> Void
    let onZoomIn: () -> Void
    let onZoomOut: () -> Void
    let onZoomReset: () -> Void

    var body: some View {
        Group {
            Button("", action: onFind)
                .keyboardShortcut("f", modifiers: .command)
            Button("", action: onZoomIn)
                .keyboardShortcut("+", modifiers: .command)
            Button("", action: onZoomIn)
                .keyboardShortcut("=", modifiers: .command)
            Button("", action: onZoomOut)
                .keyboardShortcut("-", modifiers: .command)
            Button("", action: onZoomReset)
                .keyboardShortcut("0", modifiers: .command)
        }
        .labelsHidden()
        .opacity(0.001)
        .allowsHitTesting(false)
    }
}
