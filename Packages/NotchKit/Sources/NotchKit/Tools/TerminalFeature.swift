import SwiftUI
import QoLCore

@MainActor
final class NotchTerminalFeature: Feature {
    @Setting("notch-terminal.rc") var loadRC = false
    @Setting("notch-terminal.folder") var folder = NSHomeDirectory()
    @Setting("notch-terminal.font") var fontSize = 11.5
    @Published private(set) var lines: [(id: Int, text: AttributedString)] = []
    @Published private(set) var alive = false
    private var buffer = TerminalBuffer()
    private var pty: PTYProcess?
    private var generation = 0
    private var flushing = false
    private(set) var history: [String] = []

    init() {
        super.init(FeatureInfo(id: "notch-terminal", title: "Terminal", summary: "A small zsh terminal in the notch. A command runs only when you press Return.", icon: "terminal", category: .notch, risk: .caution, keywords: ["shell", "zsh", "command line"],
                               limitations: "Made for quick commands. Full-screen programs such as vim, top or less do not draw correctly, and there is no Tab completion."))
    }
    override func stop() { pty?.terminate(); pty = nil; generation += 1; alive = false; buffer = TerminalBuffer(); lines = [] }

    /// A private startup folder: the user's PATH, a plain prompt, and no line editor (its escape codes would be noise here).
    static func startupFiles(in dir: URL, loadRC: Bool) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let load = { (f: String) in "[[ -r \"$HOME/\(f)\" ]] && source \"$HOME/\(f)\"\n" }
        try load(".zshenv").write(to: dir.appendingPathComponent(".zshenv"), atomically: true, encoding: .utf8)
        try load(".zprofile").write(to: dir.appendingPathComponent(".zprofile"), atomically: true, encoding: .utf8)
        try ((loadRC ? load(".zshrc") : "") + """
        unsetopt zle prompt_cr prompt_sp 2>/dev/null
        precmd_functions=(); preexec_functions=()
        PROMPT='%F{cyan}%1~%f %(?.%F{green}.%F{red})❯%f '; RPROMPT=''
        unset HISTFILE; SAVEHIST=0

        """).write(to: dir.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
    }
    static func environment(_ zdot: URL) -> [String: String] {
        var e = ProcessInfo.processInfo.environment.filter { ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "SSH_AUTH_SOCK", "__CF_USER_TEXT_ENCODING"].contains($0.key) }
        e["HOME"] = e["HOME"] ?? NSHomeDirectory(); e["LANG"] = e["LANG"] ?? "en_US.UTF-8"; e["SHELL"] = "/bin/zsh"; e["TERM"] = "xterm-256color"; e["TERM_PROGRAM"] = "BigQoL"
        e["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"; e["CLICOLOR"] = "1"; e["PAGER"] = "cat"; e["GIT_PAGER"] = "cat"; e["ZDOTDIR"] = zdot.path
        return e
    }

    /// The shell starts the first time the tab is opened, not when the app starts.
    func launch() {
        guard pty == nil, isRunning || Settings.isTesting else { return }
        let dir = Settings.supportDirectory.appendingPathComponent("Terminal", isDirectory: true)
        generation += 1; let g = generation
        do {
            try Self.startupFiles(in: dir, loadRC: loadRC)
            var isDir: ObjCBool = false
            let cwd = FileManager.default.fileExists(atPath: folder, isDirectory: &isDir) && isDir.boolValue ? folder : NSHomeDirectory()
            pty = try PTYProcess(path: "/bin/zsh", args: ["-l", "-i"], env: Self.environment(dir), cwd: cwd, output: { [weak self] d in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.receive(d, g) } }
            }, ended: { [weak self] _ in DispatchQueue.main.async { MainActor.assumeIsolated { guard let self, self.generation == g else { return }; self.pty = nil; self.alive = false } } })
            alive = true
        } catch { Toast.show("Could not start zsh: \(error.localizedDescription)", icon: "exclamationmark.triangle") }
    }
    private func receive(_ d: Data, _ g: Int) {
        guard g == generation else { return }
        buffer.feed(d)
        // Fast output is drawn at most 20 times a second.
        guard !flushing else { return }
        flushing = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.flush() }
    }
    private func flush() {
        flushing = false
        // Only the tail is drawn; scrolling back further is what a real terminal is for.
        let from = max(0, buffer.lines.count - 400)
        lines = (from..<buffer.lines.count).map { ($0, Self.attributed(buffer.lines[$0])) }
    }
    static func attributed(_ cells: [TerminalBuffer.Cell]) -> AttributedString {
        var out = AttributedString(), i = 0
        while i < cells.count {
            var j = i; while j < cells.count, cells[j].style == cells[i].style { j += 1 }
            var run = AttributedString(String(cells[i..<j].map(\.char))); let s = cells[i].style
            var c: Color = (s.rgb ?? s.color.map(TerminalBuffer.rgb)).map { Color(red: Double($0 >> 16 & 255) / 255, green: Double($0 >> 8 & 255) / 255, blue: Double($0 & 255) / 255) } ?? .white.opacity(0.9)
            if s.dim { c = c.opacity(0.6) }
            run.foregroundColor = s.inverse ? .black : c
            if s.inverse { run.backgroundColor = c }
            if s.bold { run.inlinePresentationIntent = .stronglyEmphasized }
            if s.underline { run.underlineStyle = .single }
            out += run; i = j
        }
        return out
    }
    func submit(_ line: String) {
        if pty == nil { launch() }
        if !line.trimmingCharacters(in: .whitespaces).isEmpty, history.last != line { history.append(line); if history.count > 200 { history.removeFirst() } }
        pty?.write(Data((line + "\n").utf8))
    }
    func control(_ c: UInt8) { pty?.write(Data([c])) }
    func restart() { pty?.terminate(); pty = nil; generation += 1; buffer = TerminalBuffer(); lines = []; alive = false; launch() }
    func clear() { buffer.clear(); flush(); control(0x0A) }

    override var commands: [QoLCommand] { [QoLCommand(id: "notch-terminal.show", title: "Open Notch Terminal", icon: "terminal") { NotchFeature.show(tab: "notch-terminal.page") }] }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "notch-terminal.page", title: "Terminal", icon: "terminal.fill", size: .page) { TerminalPage(f: self) }] }
    override var settingsView: AnyView? { AnyView(TerminalSettings(f: self)) }
}
private struct TerminalSettings: View {
    @ObservedObject var f: NotchTerminalFeature
    var body: some View {
        SettingsGroup("Terminal", footer: "Changes apply to the next session.") {
            SettingsRow("Load my .zshrc", detail: "Adds your aliases. Prompt themes are replaced by a plain prompt.") { Toggle("", isOn: $f.loadRC).toggleStyle(.switch) }
            SettingsRow("Start in", detail: f.folder) { Button("Choose…") { let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; NSApp.activate(); if p.runModal() == .OK, let u = p.url { f.folder = u.path } } }
            SliderRow("Text size", value: $f.fontSize, in: 9...16) { "\(Int($0)) pt" }
        }
    }
}

struct TerminalPage: View {
    @ObservedObject var f: NotchTerminalFeature
    @State private var text = ""
    @State private var recall: Int?
    @FocusState private var focused: Bool
    var body: some View {
        VStack(spacing: 8) {
            ScrollViewReader { p in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(f.lines, id: \.id) { l in Text(l.text.characters.isEmpty ? AttributedString(" ") : l.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                        Color.clear.frame(height: 1).id("end")
                    }.font(.system(size: f.fontSize, design: .monospaced))
                }.scrollIndicators(.never)
                .onChange(of: f.lines.last?.id) { p.scrollTo("end", anchor: .bottom) }.onAppear { p.scrollTo("end", anchor: .bottom) }
            }.padding(10).frame(maxWidth: .infinity, maxHeight: .infinity).notchCard(12)
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Text("❯").foregroundStyle(Ink.green).font(.system(size: 12, weight: .bold, design: .monospaced))
                    TextField("Command", text: $text, prompt: Text("Type a command and press Return").foregroundStyle(Ink.tertiary)).textFieldStyle(.plain).font(.system(size: 12, design: .monospaced)).focused($focused).autocorrectionDisabled()
                        .onSubmit { f.submit(text); text = ""; recall = nil; focused = true }
                        .onKeyPress(.upArrow) { step(-1) }.onKeyPress(.downArrow) { step(1) }
                }.padding(.horizontal, 10).frame(height: 28).notchCard(9)
                GlyphButton("stop.fill", "Interrupt (Control-C)", tint: Ink.red) { f.control(3) }
                GlyphButton("eraser", "Clear") { f.clear() }
                GlyphButton("arrow.clockwise", "New session") { f.restart() }
            }
        }.onAppear { f.launch(); focused = true }
        .onKeyPress(phases: .down) { k in
            guard k.modifiers == .control else { return .ignored }
            switch k.key { case "c": f.control(3); return .handled; case "d": f.control(4); return .handled; case "l": f.clear(); return .handled; default: return .ignored }
        }
    }
    private func step(_ d: Int) -> KeyPress.Result {
        guard !f.history.isEmpty else { return .ignored }
        let i = (recall ?? f.history.count) + d
        if i >= f.history.count { recall = nil; text = "" } else { recall = max(0, i); text = f.history[max(0, i)] }
        return .handled
    }
}
