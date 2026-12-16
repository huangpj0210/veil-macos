// Standalone fixtures. No application model, Host or network connection.
import AppKit
import SwiftUI
import VeilUI

struct Sample: Identifiable {
    let id: String
    let sent: Bool
    let text: String
    let wide: Bool
    init(_ id: String, _ sent: Bool, _ text: String, wide: Bool = false) {
        self.id = id
        self.sent = sent
        self.text = text
        self.wide = wide
    }
}

struct Preview: View {
    var startAtBottom = false
    let member = MessageAuthor(name: "林知夏", glyph: "v1.cat.glance.0", color: "#548FE1")
    @State var rows = [
        Sample("1", true, "周六去苏州，想慢慢走一圈。"),
        Sample("2", true, "帮我排个半日路线，最好能留点时间喝茶。"),
        Sample("3", false, "好，上午从北寺塔出发。"),
        Sample("4", false, "先去**拙政园**看晨光，再沿着平江路往南走。中间留一小时坐下来喝茶，不用赶着打卡。"),
        Sample("5", false, """
        | 时间 | 地点 | 行程建议 |
        | --- | --- | --- |
        | 08:30 | 拙政园 | 先看远香堂，再沿水边走到小飞虹。 |
        | 10:00 | 平江路 | 走河边的小巷，路过石桥可以停下来拍照。 |
        | 11:00 | 茶馆 | 找个临窗的位置，试试碧螺春。 |
        """, wide: true),
        Sample("6", true, "把路线写成一行 Swift 数组吧。"),
        Sample("7", false, "```swift\nlet stops = [\"拙政园\", \"平江路\", \"茶馆\"]\n```", wide: true)
    ]
    @State var draft = ""
    @State var hover: String?
    var body: some View {
        let start: Int64 = 1_800_000_000_000
        let groups = ChatGrouping.groups(rows.enumerated().map {
            ($0.element.id, $0.element.sent ? .user : .member("demo"), start + Int64($0.offset) * 30_000, false)
        })
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                MemberAvatarView(member, size: ChatLayout.avatar)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: member.name).font(.system(size: 14, weight: .semibold))
                    Text("模拟对话 · 旅行规划").font(.system(size: 11.5)).foregroundStyle(VeilTheme.chatInk)
                }
                Spacer()
                Image(systemName: "magnifyingglass").frame(width: 32)
                Image(systemName: "sidebar.right").frame(width: 32)
            }.frame(maxWidth: ChatLayout.column, minHeight: 60).padding(.horizontal, ChatLayout.inset)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: ChatLayout.rowGap) {
                        ChatDateDivider(label: "今天", isDay: true)
                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                            let group = groups[row.id] ?? ChatGrouping()
                            ChatMessageFrame(author: row.sent ? nil : member, ms: start + Int64(index) * 30_000,
                                             grouping: group, wide: row.wide, actionsVisible: interactive && hover == row.id) {
                                if row.sent {
                                    Text(verbatim: row.text).font(.system(size: ChatLayout.bodySize)).lineSpacing(3)
                                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                                        .foregroundStyle(.white).chatBubble(sent: true, grouping: group)
                                } else {
                                    MarkdownView(row.text, fontSize: ChatLayout.bodySize)
                                        .chatBubble(sent: false, grouping: group)
                                }
                            } actions: {
                                Button {
                                    draft = "> " + row.text + "\n\n"
                                } label: { Image(systemName: "arrowshape.turn.up.left").frame(width: 28, height: 28) }
                                    .buttonStyle(.plain)
                            }
                            .contentShape(Rectangle()).onHover { hover = $0 ? row.id : nil }
                            .id(row.id)
                        }
                    }.frame(maxWidth: ChatLayout.column).padding(.horizontal, ChatLayout.inset).padding(.vertical, 12)
                }
                .task {
                    guard startAtBottom else { return }
                    try? await Task.sleep(for: .milliseconds(200))
                    proxy.scrollTo(rows.last?.id, anchor: .bottom)
                }
                .onChange(of: rows.count) { proxy.scrollTo(rows.last?.id, anchor: .bottom) }
                VStack(spacing: 5) {
                    TextField("给林知夏发消息", text: $draft, axis: .vertical).textFieldStyle(.plain)
                        .font(.system(size: 14)).lineLimit(1...5).frame(minHeight: 36, alignment: .topLeading)
                        .padding(.horizontal, 4)
                    HStack(spacing: 8) {
                        Image(systemName: "plus").frame(width: 24)
                        Button { draft += "🙂" } label: { Image(systemName: "face.smiling").frame(width: 24) }
                        Spacer()
                        Button { proxy.scrollTo(rows.last?.id, anchor: .bottom) } label: {
                            Image(systemName: "arrow.down.to.line").frame(width: 28, height: 28)
                                .foregroundStyle(VeilTheme.chatAccent).background(VeilTheme.chatSelected, in: Circle())
                        }
                        Text("3%").font(.caption)
                        Button {
                            rows.append(Sample(UUID().uuidString, true, draft))
                            draft = ""
                        } label: {
                            Image(systemName: "arrow.up").foregroundStyle(.white).frame(width: 32, height: 32)
                                .background(draft.isEmpty ? VeilTheme.secondaryText : VeilTheme.chatSent, in: Circle())
                        }.disabled(draft.isEmpty)
                    }.buttonStyle(.plain).foregroundStyle(VeilTheme.chatInk)
                }.padding(10).background(ChatComposerSurface(focused: false))
                .frame(maxWidth: ChatLayout.column).padding(.horizontal, ChatLayout.inset).padding(.vertical, 12)
            }
        }.background(VeilTheme.background)
    }
}

let app = NSApplication.shared
let interactive = CommandLine.arguments.contains("--interactive")
app.setActivationPolicy(interactive ? .regular : .prohibited)
let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: 800, height: 850),
                      styleMask: interactive ? [.titled, .closable, .resizable] : [.borderless], backing: .buffered, defer: false)
window.title = "Veil · 模拟聊天（仅内存）"
window.isReleasedWhenClosed = false
if interactive {
    window.contentView = NSHostingView(rootView: Preview())
    window.contentMinSize = NSSize(width: 350, height: 400)
    window.center()
    window.makeKeyAndOrderFront(nil)
    app.activate(ignoringOtherApps: true)
    _ = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
        MainActor.assumeIsolated { NSApp.terminate(nil) }
    }
    app.run()
} else {
    for (name, width, height, dark) in [("light", 840, 840, false), ("dark", 390, 970, true), ("narrow", 365, 583, false)] {
        let host = NSHostingView(rootView: Preview(startAtBottom: name == "narrow").environment(\.locale, Locale(identifier: "zh-Hans")).environment(\.colorScheme, dark ? .dark : .light))
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        window.setContentSize(NSSize(width: width, height: height))
        window.orderBack(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.55))
        host.layoutSubtreeIfNeeded()
        let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])!.write(to:
            URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(name + ".png"))
    }
    window.orderOut(nil)
}
