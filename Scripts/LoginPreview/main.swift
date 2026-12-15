import SwiftUI
import VeilProtocol
import VeilClientRuntime
import VeilUI
@testable import Veil

// A standalone process. No HostStore, VPClient, shell, browser, pasteboard or account access.
let drivers = ["antigravity", "claude", "codex", "devin", "grok", "kimi", "kiro", "pi", "opencode", "zcode"]
let phases: [LoginProgress] = [.preparing, .choice, .browser, .secret, .submitted, .verifying, .verified,
                               .startFailed, .failed, .cancelled, .timedOut, .disconnected, .enter, .confirm]

func fixture(_ driver: String, _ phase: LoginProgress, selected: Bool) -> VPLoginChallenge {
    .with {
        if phase == .choice {
            $0.kind = .choice
            $0.selection = selected ? "browser" : "device code"
        } else if phase == .browser || phase == .secret {
            $0.kind = phase == .secret ? .secret : .browser
            let domains = ["codex":"auth.openai.com", "grok":"accounts.x.ai", "antigravity":"accounts.google.com",
                           "claude":"claude.ai", "devin":"app.devin.ai", "kimi":"www.kimi.ai", "kiro":"view.awsapps.com", "zcode":"z.ai"]
            $0.authorizationURL = "https://\(domains[driver] ?? "github.com")/fixture"
            if driver == "kimi" || driver == "kiro" { $0.deviceCode = "DEMO-0000" }
        }
    }
}

@MainActor func checkStore() {
    for driver in drivers {
        let store = SetupStore(instanceID: "sample")
        store.beginSetup(nil, action: .login, target: "demo")
        precondition(store.loginProgress == .preparing && store.isRunning && store.setupStage == nil)
        var update = VPProviderSetupUpdate()
        update.flow = .with { $0.instanceID = "sample"; $0.driver = driver; $0.phase = .idle }
        update.reset = true
        store.receive(update)
        precondition(store.loginProgress == .preparing)
        update.flow.action = .login
        update.flow.stepAction = .login
        update.flow.loginTarget = "demo"
        update.flow.startedAtMs = 1234
        update.flow.phase = .running
        update.flow.step = 1
        update.flow.acceptsInput = driver != "kimi"
        update.login = fixture(driver, .browser, selected: true)
        update.output = Data("SIMULATED_ECHO".utf8)
        store.receive(update)
        precondition(store.loginProgress == .browser && store.link != nil && !store.hasOutput && store.lastLine == nil)
        store.detach()
        precondition(store.link == nil && store.loginProgress == .disconnected)
        update.flow.phase = .verifying
        store.receive(update)
        precondition(store.loginProgress == .verifying && store.challenge.deviceCode.isEmpty)
        update.flow.phase = .succeeded
        update.flow.verifiedLoginTarget = "demo"
        store.receive(update)
        precondition(store.loginProgress == .verified && !store.isRunning && store.screen.text.isEmpty)
        store.beginSetup(nil, action: .login, target: "second")
        store.receive(update)
        precondition(store.loginProgress == .preparing)
        store.setupStartFailed()
        precondition(store.loginProgress == .startFailed && !store.isRunning)
    }
}

@Observable final class Demo {
    var driver = "devin"
    var phase = LoginProgress.choice
    var opened = false
    var target = "" {
        didSet {
            guard oldValue != target else { return }
            opened = false
            generation += 1
            if !target.isEmpty { phase = .browser }
        }
    }

    var provider: VPProviderInstance? {
        guard driver == "pi" || driver == "opencode" else { return nil }
        let names = ["openai-codex": "OpenAI (ChatGPT Plus/Pro)",
                     "openai": driver == "pi" ? "OpenAI" : "OpenAI (ChatGPT Plus/Pro)",
                     "github-copilot": "GitHub Copilot", "xai": "xAI", "poe": "Poe", "gitlab": "GitLab",
                     "anthropic": "Anthropic", "kimi-coding": "Kimi For Coding", "openrouter": "OpenRouter", "meta": "Meta"]
        return .with {
            $0.id = "sample"
            $0.driver = driver
            $0.state = .ready
            $0.models = [.with { $0.providerID = "existing" }]
            $0.capabilities.loginTargetKind = .modelProvider
            $0.capabilities.modelProviders = targets.map { id in .with { $0.id = id; $0.displayName = names[id]! } }
        }
    }

    func verify(_ evidence: String) {
        guard phase == .verifying else { return }
        let flow = VPSetupFlow.with {
            $0.phase = .succeeded
            $0.loginTarget = target
            $0.verifiedLoginTarget = evidence
        }
        phase = LoginProgress(flow: flow, challenge: .init())
    }
    var targets: [String] {
        switch driver {
        case "pi": ["openai-codex", "openai", "anthropic", "github-copilot", "kimi-coding", "xai", "openrouter", "meta"]
        case "opencode": ["openai", "github-copilot", "xai", "poe", "gitlab"]
        case "kimi": ["mainland-cn", "global"]
        case "zcode": ["bigmodel", "zai"]
        default: []
        }
    }
    var generation = 0
    private var cliRow = 0
    private var parser = LoginInteraction()

    init() { start() }

    var presentation: VPLoginChallenge {
        if driver == "devin", phase == .choice || phase == .secret { return parser.challenge }
        var result = fixture(driver, phase, selected: cliRow == 0)
        if !target.isEmpty && !result.authorizationURL.isEmpty {
            let hosts = ["openai":"auth.openai.com", "openai-codex":"auth.openai.com", "anthropic":"claude.ai",
                         "github-copilot":"github.com", "xai":"accounts.x.ai", "kimi-coding":"kimi.com",
                         "openrouter":"openrouter.ai", "meta":"meta.com", "poe":"poe.com", "gitlab":"gitlab.com",
                         "mainland-cn":"www.kimi.com", "global":"www.kimi.ai", "zai":"z.ai", "bigmodel":"bigmodel.cn"]
            if let site = hosts[target] { result.authorizationURL = "https://\(site)/fixture" }
        }
        return result
    }

    // Only the simulated CLI computes a row. The view receives the parser's
    // response to a complete or incremental repaint, as in the production UI.
    func redraw(_ indices: [Int], header: Bool = false) {
        let rows = indices.map { index in
            (index == cliRow ? "❭ " : "  ") + "\(index + 1) " + DevinLoginMenu.methods[index]
        }.joined(separator: "\r\n")
        let text = (header ? "How would you like to log in?\r\n" : "") + rows
        parser.feed(Data("\u{1b}[?2026h\(text)\u{1b}[?2026l".utf8), driver: driver, acceptsInput: true)
    }

    func ambiguous() {
        generation += 1
        parser.feed(Data("\u{1b}[?2026hHow would you like to log in?\r\n❭ 1 Unknown\u{1b}[?2026l".utf8),
                    driver: driver, acceptsInput: true)
    }

    func start() {
        generation += 1
        target = ""
        opened = false
        cliRow = 0
        parser = LoginInteraction()
        phase = driver == "devin" ? .choice : .browser
        if driver == "devin" { redraw([0, 1, 2], header: true) }
    }

    func respond(_ value: String) {
        generation += 1
        if value == "\u{1b}[A" || value == "\u{1b}[B" {
            let old = cliRow
            cliRow = (old + (value.hasSuffix("B") ? 1 : 2)) % 3
            parser.answered(Data(value.utf8))
            redraw([old, cliRow].sorted())
        } else if value == "\u{1b}" || value == "n\r" {
            phase = .cancelled
        } else if phase == .choice && driver == "devin" {
            guard parser.challenge.choices.contains(parser.challenge.selection) else { return }
            parser.answered(Data("\r".utf8))
            if cliRow == 0 { phase = .browser }
            else {
                let prompt = cliRow == 1 ? "Paste your token:" : "What domain do you use Devin on?"
                parser.feed(Data(prompt.utf8), driver: driver, acceptsInput: true)
                phase = .secret
            }
        } else { phase = .submitted }
    }
}

struct DemoView: View {
    @Bindable var demo: Demo
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("离线模拟 · 不连接 Host 或网络 · 请勿输入真实凭据").foregroundStyle(.orange).font(.headline)
            HStack {
                Picker("Agent", selection: $demo.driver) {
                    ForEach(drivers, id: \.self) { driver in Text(verbatim: VeilLabels.driver(driver)).tag(driver) }
                }
                Picker("模拟阶段", selection: $demo.phase) {
                    ForEach(phases, id: \.self) { phase in Text(phase.title).tag(phase) }
                }
            }
            .onChange(of: demo.driver) { demo.start() }
            .onChange(of: demo.phase) { if demo.phase == .choice && demo.driver == "devin" { demo.start() } }
            Divider()
            if !demo.targets.isEmpty {
                Picker("模拟目标", selection: $demo.target) {
                    Text("请选择区域或提供商").tag("")
                    ForEach(demo.targets, id: \.self) { id in
                        Text(verbatim: demo.provider.map { $0.loginTargetName(id) + " · " + id } ?? id).tag(id)
                    }
                }
                if demo.provider != nil {
                    HStack {
                        Text("已有连接 · 示例提供商（保持不变）").foregroundStyle(.secondary)
                        Spacer()
                        Button("模拟仅返回其他提供商") { demo.verify("existing") }
                            .disabled(demo.phase != .verifying || demo.target.isEmpty)
                    }
                }
            }
            if demo.targets.isEmpty || !demo.target.isEmpty {
                LoginPanel(driver: demo.driver, phase: demo.phase, challenge: demo.presentation,
                       canInput: demo.driver != "kimi", providerName: demo.provider?.loginTargetName(demo.target),
                       open: { demo.opened = true }, send: demo.respond)
                    .id("\(demo.driver)-\(demo.generation)-\(demo.phase)")
            }
            if demo.opened { Text("模拟点击已收到，未打开浏览器。").foregroundStyle(.secondary) }
            Spacer(minLength: 0)
            Divider()
            HStack {
                Button("重试") { let previous = demo.target; demo.start(); demo.target = previous }
                Button("取消") { demo.phase = .cancelled }
                if demo.driver == "devin" && demo.phase == .choice {
                    Button("模拟未知菜单") { demo.ambiguous() }
                }
                Spacer()
                Button("模拟进入验证") { demo.phase = .verifying }
                Button("模拟验证成功") { demo.verify(demo.target) }.disabled(demo.phase != .verifying)
                Button("模拟失败") { demo.phase = .failed }
            }
        }
        .padding(22).frame(width: 660, height: 540).background(VeilTheme.background)
    }
}

let app = NSApplication.shared
checkStore()
let demo = Demo()
let view = NSHostingView(rootView: DemoView(demo: demo))
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 540),
                      styleMask: [.titled, .closable], backing: .buffered, defer: false)
window.title = "Veil · 登录交互模拟"
window.contentView = view
window.isReleasedWhenClosed = false
if CommandLine.arguments.contains("--check") {
    window.setFrameOrigin(NSPoint(x: -4000, y: 0))
    window.makeKeyAndOrderFront(nil)
    for driver in drivers {
        demo.driver = driver
        demo.start()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        if let first = demo.targets.first { demo.target = first }
        RunLoop.main.run(until: Date().addingTimeInterval(0.09))
        func capture(_ driver: String) throws {
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let directory = Bundle.main.bundleURL.deletingLastPathComponent()
            try bitmap.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent(driver + ".png"))
        }
        try capture(driver)
        if let provider = demo.provider {
            let store = SetupStore(instanceID: provider.id)
            store.beginSetup(provider, action: .login, target: demo.target)
            var update = VPProviderSetupUpdate()
            update.flow = .with {
                $0.instanceID = provider.id; $0.action = .login; $0.stepAction = .login
                $0.loginTarget = demo.target; $0.startedAtMs = 5678; $0.phase = .verifying
            }
            for (suffix, expected) in [("checking", "正在验证"), ("other", "未能验证"), ("verified", "已验证")] {
                demo.phase = .verifying
                store.receive(update)
                if suffix != "checking" {
                    let evidence = suffix == "other" ? "existing" : demo.target
                    demo.verify(evidence)
                    var verdict = update
                    verdict.flow.phase = .succeeded
                    verdict.flow.verifiedLoginTarget = evidence
                    store.receive(verdict)
                }
                let status = store.providerStatus(for: provider)!
                precondition(status.phase == demo.phase && status.message!.hasPrefix(expected))
                precondition(status.message!.contains("OpenAI (ChatGPT Plus/Pro)"))
                precondition(provider.connectedModelProviders == ["existing": 1])
                if suffix == "verified" {
                    var connected = provider
                    connected.models.append(.with { $0.providerID = demo.target })
                    precondition(store.providerBanner(for: connected)?.phase == .verified)
                    precondition(store.providerBanner(for: provider) == nil)
                } else {
                    precondition(store.providerBanner(for: provider)?.phase == demo.phase)
                }
                try capture(driver + "-" + suffix)
            }
            demo.target = demo.targets[1]
            precondition(demo.phase == .browser)
            store.beginSetup(provider, action: .login, target: demo.target)
            store.receive(update)
            precondition(store.loginTarget == demo.target && store.loginProgress == .preparing)
        }
    }
    demo.driver = "devin"
    demo.start()
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    for (code, symbol, expected) in [(125,"\u{f701}",1), (125,"\u{f701}",2), (126,"\u{f700}",1), (126,"\u{f700}",0), (126,"\u{f700}",2), (125,"\u{f701}",0)] {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: symbol,
            charactersIgnoringModifiers: symbol, isARepeat: false, keyCode: UInt16(code))!
        window.sendEvent(event)
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        guard demo.presentation.selection == DevinLoginMenu.methods[expected], demo.phase == .choice else {
            print("Keyboard mismatch", expected, demo.presentation.selection); exit(1)
        }
    }
    for row in 0..<3 {
        demo.start()
        for _ in 0..<row { demo.respond("\u{1b}[B") }
        precondition(demo.phase == .choice)
        demo.respond("\r")
        precondition(demo.phase == (row == 0 ? .browser : .secret))
        if row != 0 { precondition(demo.presentation.selection == (row == 1 ? "token" : "domain")) }
    }
    demo.start()
    demo.ambiguous()
    demo.respond("\r")
    precondition(demo.phase == .choice && demo.presentation.selection.isEmpty)
    print("Pi/OpenCode target checks passed. 10 simulated stores and panels checked. Keyboard 1 → 2 → 3 → 2 → 1 → 3 → 1, explicit confirmation and fallback passed.")
} else {
    _ = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
        MainActor.assumeIsolated { NSApplication.shared.terminate(nil) }
    }
    app.setActivationPolicy(.regular)
    window.center()
    window.makeKeyAndOrderFront(nil)
    app.activate(ignoringOtherApps: true)
    app.run()
}
