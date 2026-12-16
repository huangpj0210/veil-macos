import AppKit
import SwiftUI
import VeilProtocol
import VeilUI

// MARK: - Pieces

/// An agent (or Favorites) in the picker's left column. Agents appear by
/// name only (requirements §7.3 C6); the dot shows whether they can run.
struct RailRow<Icon: View>: View {
    let title: String
    let caption: String?
    /// Its models are on show.
    let selected: Bool
    /// The current selection runs on it.
    let active: Bool
    let namespace: Namespace.ID
    var expanded: Bool? = nil
    @ViewBuilder let icon: Icon
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                icon.frame(width: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title)
                        .font(.system(size: 13, weight: selected ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    if let caption { Text(verbatim: caption).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1) }
                }
                Spacer(minLength: 4)
                if let expanded {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                } else if active { Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Color.accentColor) }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(minHeight: 32)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.09))
                        .matchedGeometryEffect(id: "selection", in: namespace)
                } else if hovering {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.045))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(Text(verbatim: [title, caption].compactMap { $0 }.joined(separator: " · ")))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A picker row: a rounded highlight on hover or keyboard focus, as in the
/// system's lists and menus.
struct PickerRowStyle: ButtonStyle {
    static let trailing: CGFloat = 8
    var highlighted = false
    var tracksHover = true

    func makeBody(configuration: Configuration) -> some View {
        PickerRowLabel(configuration: configuration, highlighted: highlighted, tracksHover: tracksHover)
    }
}

private struct PickerRowLabel: View {
    let configuration: ButtonStyleConfiguration
    let highlighted: Bool
    let tracksHover: Bool
    @State private var hovering = false

    var body: some View {
        configuration.label
            .background(Color.primary.opacity(configuration.isPressed ? 0.12 : highlighted || (tracksHover && hovering) ? 0.075 : 0),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .onHover { hovering = $0 }
    }
}

struct StarButton: View {
    static let size: CGFloat = 18
    let on: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: on ? "star.fill" : "star")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(on ? AnyShapeStyle(Color.yellow) : AnyShapeStyle(.secondary))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: Self.size, height: Self.size)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Text(on ? "picker.favorite.remove" : "picker.favorite.add"))
        .accessibilityLabel(Text(on ? "picker.favorite.remove" : "picker.favorite.add"))
    }
}

/// A key-equivalent hint such as ⌘1.
struct Keycap: View {
    static let width: CGFloat = 30
    let text: String

    var body: some View {
        Text(verbatim: text)
            .font(.system(size: 11, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .frame(width: Self.width, height: 18)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// The system text field, so typing and input methods behave as anywhere on
/// the Mac. ↑↓ move the highlight, Return picks it, Esc clears, then closes,
/// ⌘1–⌘9 pick a row.
struct PickerSearchField: NSViewRepresentable {
    @Binding var text: String
    let move: (Int) -> Void
    let submit: () -> Void
    let cancel: () -> Void
    /// ⌘ and a digit; returns whether a row was there.
    let shortcut: (Int) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = FocusingTextField()
        field.placeholderString = String(localized: "picker.search")
        field.font = .systemFont(ofSize: 13)
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.stringValue = text
        field.delegate = context.coordinator
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        (field as? FocusingTextField)?.onShortcut = shortcut
        let editor = field.currentEditor() as? NSTextView
        guard field.stringValue != text, editor?.hasMarkedText() != true else { return }
        field.stringValue = text
        if let editor, editor.string != text { editor.string = text }
    }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PickerSearchField

        init(_ parent: PickerSearchField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp(_:)): parent.move(-1)
            case #selector(NSResponder.moveDown(_:)): parent.move(1)
            case #selector(NSResponder.insertNewline(_:)):
                guard !textView.hasMarkedText() else { return false }
                parent.submit()
            case #selector(NSResponder.cancelOperation(_:)):
                guard !textView.hasMarkedText() else { return false }
                if textView.string.isEmpty {
                    parent.cancel()
                } else {
                    control.stringValue = ""
                    parent.text = ""
                }
            default:
                return false
            }
            return true
        }
    }
}

/// Takes keyboard focus as soon as the picker opens, and ⌘1–⌘9 while its
/// window is key. Key equivalents do not reach views inside the floating
/// panel, so a local monitor takes them before the menus do.
private final class FocusingTextField: NSTextField {
    var onShortcut: ((Int) -> Bool)?
    private nonisolated(unsafe) var monitor: Any?

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  let digit = event.charactersIgnoringModifiers.flatMap(Int.init), (1...9).contains(digit), self.onShortcut?(digit) == true
            else { return event }
            return nil
        }
        Task { @MainActor [weak self] in
            guard let self, let window = self.window else { return }
            window.makeFirstResponder(self)
        }
    }
}

extension VPProviderInstance {
    /// Ready, busy, or in need of the user.
    var statusTint: Color {
        switch state {
        case .ready, .updateAvailable: VeilTheme.added
        case .error: VeilTheme.danger
        case .checking, .installing, .loggingIn: VeilTheme.secondaryText
        default: VeilTheme.warning
        }
    }
}
