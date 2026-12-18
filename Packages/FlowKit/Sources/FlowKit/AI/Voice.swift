import AppKit
import AVFoundation
import Speech
import SwiftUI
import Carbon.HIToolbox
import QoLCore

/// Microphone → level meter and converted buffers. The tap runs on an audio thread.
final class MicCapture: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private var tapped = false
    func start(format want: AVAudioFormat?, level: @escaping @Sendable (Float) -> Void, buffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        let n = engine.inputNode, f = n.outputFormat(forBus: 0)
        guard f.sampleRate > 0, f.channelCount > 0 else { throw FeatureError("No microphone is available") }
        let out = want ?? f, conv = out == f ? nil : AVAudioConverter(from: f, to: out)
        n.installTap(onBus: 0, bufferSize: 2048, format: f) { b, _ in
            level(Self.level(b))
            guard let conv else { buffer(b); return }
            if let c = Self.convert(b, conv, out) { buffer(c) }
        }
        tapped = true; engine.prepare()
        do { try engine.start() } catch { stop(); throw error }
    }
    func stop() { if tapped { engine.inputNode.removeTap(onBus: 0); tapped = false }; engine.stop() }
    static func convert(_ b: AVAudioPCMBuffer, _ c: AVAudioConverter, _ f: AVAudioFormat) -> AVAudioPCMBuffer? {
        let cap = AVAudioFrameCount((Double(b.frameLength) * f.sampleRate / b.format.sampleRate).rounded(.up)) + 32
        guard let o = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: cap) else { return nil }
        var given = false, e: NSError?
        c.convert(to: o, error: &e) { _, s in if given { s.pointee = .noDataNow; return nil }; given = true; s.pointee = .haveData; return b }
        return e == nil && o.frameLength > 0 ? o : nil
    }
    /// 0…1, from −50 dB to 0 dB.
    static func level(_ b: AVAudioPCMBuffer) -> Float {
        guard let d = b.floatChannelData?[0], b.frameLength > 0 else { return 0 }
        var s: Float = 0; for i in 0..<Int(b.frameLength) { s += d[i] * d[i] }
        return max(0, min(1, (20 * log10(max(sqrt(s / Float(b.frameLength)), 1e-6)) + 50) / 50))
    }
}

/// Final text plus the part that may still change.
struct TranscriptText: Equatable { var final = "", volatile = ""
    var all: String { (final + volatile).trimmed }
    mutating func add(_ s: String, isFinal: Bool) { if isFinal { if let l = final.last, !l.isWhitespace, let f = s.first, !f.isWhitespace, !f.isPunctuation { final += " " }; final += s; volatile = "" } else { volatile = (final.last.map { !$0.isWhitespace } ?? false) && s.first?.isWhitespace == false ? " " + s : s } } }

@MainActor protocol DictationEngine: AnyObject {
    func start(locale: Locale, level: @escaping @MainActor (Float) -> Void, text: @escaping @MainActor (TranscriptText) -> Void, status: @escaping @MainActor (String) -> Void) async throws
    func finish() async throws -> String
    func cancel() async
}

@available(macOS 26, *)
@MainActor final class AnalyzerEngine: DictationEngine {
    private let mic = MicCapture(); private var analyzer: SpeechAnalyzer?, input: AsyncStream<AnalyzerInput>.Continuation?, reader: Task<Void, Error>?, text = TranscriptText()
    static func transcriber(_ l: Locale, live: Bool) async throws -> SpeechTranscriber {
        guard SpeechTranscriber.isAvailable, let s = await SpeechTranscriber.supportedLocale(equivalentTo: l) else { throw FeatureError("On-device transcription does not support \(Locale.current.localizedString(forIdentifier: l.identifier) ?? l.identifier) on this Mac") }
        return SpeechTranscriber(locale: s, preset: live ? .progressiveTranscription : .transcription)
    }
    static func prepare(_ t: SpeechTranscriber, status: @MainActor (String) -> Void) async throws {
        if let r = try await AssetInventory.assetInstallationRequest(supporting: [t]) { status("Downloading the language model from Apple…"); try await r.downloadAndInstall() }
    }
    func start(locale: Locale, level: @escaping @MainActor (Float) -> Void, text show: @escaping @MainActor (TranscriptText) -> Void, status: @escaping @MainActor (String) -> Void) async throws {
        let t = try await Self.transcriber(locale, live: true); try await Self.prepare(t, status: status); try Task.checkCancellation()
        let a = SpeechAnalyzer(modules: [t]), f = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [t]); analyzer = a
        let (stream, k) = AsyncStream.makeStream(of: AnalyzerInput.self); input = k
        reader = Task { [weak self] in for try await r in t.results { guard let self else { return }; self.text.add(String(r.text.characters), isFinal: r.isFinal); show(self.text) } }
        try await a.start(inputSequence: stream); try Task.checkCancellation()
        try mic.start(format: f, level: { l in Task { @MainActor in level(l) } }, buffer: { k.yield(AnalyzerInput(buffer: $0)) })
    }
    func finish() async throws -> String { mic.stop(); input?.finish(); try await analyzer?.finalizeAndFinishThroughEndOfInput(); try await reader?.value; return text.all }
    func cancel() async { mic.stop(); input?.finish(); reader?.cancel(); await analyzer?.cancelAndFinishNow() }

    static func transcribe(_ file: URL, locale: Locale, status: @MainActor (String) -> Void) async throws -> String {
        let t = try await transcriber(locale, live: false); try await prepare(t, status: status); status("Transcribing…")
        let a = SpeechAnalyzer(modules: [t]), audio = try AVAudioFile(forReading: file)
        let collect = Task { var x = TranscriptText(); for try await r in t.results where r.isFinal { x.add(String(r.text.characters), isFinal: true) }; return x.all }
        do {
            if let end = try await a.analyzeSequence(from: audio) { try await a.finalizeAndFinish(through: end) } else { await a.cancelAndFinishNow() }
            return try await withTaskCancellationHandler { try await collect.value } onCancel: { collect.cancel() }
        } catch { collect.cancel(); await a.cancelAndFinishNow(); throw error }
    }
}

/// macOS 15, and languages the newer engine lacks. Never leaves the Mac: recognition fails rather than using Apple's servers.
@MainActor final class RecognizerEngine: DictationEngine {
    private let mic = MicCapture(); private var task: SFSpeechRecognitionTask?, request: SFSpeechAudioBufferRecognitionRequest?, text = "", failure: Error?, done = false, waiter: CheckedContinuation<Void, Never>?
    static func recognizer(_ l: Locale) throws -> SFSpeechRecognizer {
        guard let r = SFSpeechRecognizer(locale: l), r.isAvailable else { throw FeatureError("Speech recognition is not available for this language") }
        guard r.supportsOnDeviceRecognition else { throw FeatureError("This language has no on-device recognition. Add it under System Settings → Keyboard → Dictation.") }; return r
    }
    func start(locale: Locale, level: @escaping @MainActor (Float) -> Void, text show: @escaping @MainActor (TranscriptText) -> Void, status: @escaping @MainActor (String) -> Void) async throws {
        let r = try Self.recognizer(locale), q = SFSpeechAudioBufferRecognitionRequest(); q.requiresOnDeviceRecognition = true; q.shouldReportPartialResults = true; q.addsPunctuation = true; request = q
        task = r.recognitionTask(with: q) { [weak self] res, err in let s = res?.bestTranscription.formattedString, end = res?.isFinal == true || err != nil
            Task { @MainActor in guard let self else { return }; if let s { self.text = s; show(.init(final: s)) }; if end { self.failure = err; self.done = true; self.waiter?.resume(); self.waiter = nil } } }
        try mic.start(format: nil, level: { l in Task { @MainActor in level(l) } }, buffer: { q.append($0) })
    }
    func finish() async throws -> String {
        mic.stop(); request?.endAudio()
        if !done { Task { try? await Task.sleep(for: .seconds(5)); self.waiter?.resume(); self.waiter = nil }; await withCheckedContinuation { waiter = $0 } }
        if text.isEmpty, let failure { throw failure }; return text
    }
    func cancel() async { mic.stop(); task?.cancel() }
    static func transcribe(_ u: URL, locale: Locale) async throws -> String {
        let r = try recognizer(locale), q = SFSpeechURLRecognitionRequest(url: u); q.requiresOnDeviceRecognition = true; q.addsPunctuation = true; q.shouldReportPartialResults = false
        // The recognition task is kept so that Stop (task cancellation) really ends it; otherwise it runs to the end of the file.
        final class Box: @unchecked Sendable { let lock = NSLock(); var task: SFSpeechRecognitionTask?, cancelled = false }
        let box = Box()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { k in
                let once = Once()
                let t = r.recognitionTask(with: q) { res, err in
                    if let err { once.run { k.resume(throwing: err) } } else if let res, res.isFinal { once.run { k.resume(returning: res.bestTranscription.formattedString) } }
                }
                let stop = box.lock.withLock { box.task = t; return box.cancelled }
                if stop { t.cancel(); once.run { k.resume(throwing: CancellationError()) } }
            }
        } onCancel: { box.lock.withLock { box.cancelled = true; return box.task }?.cancel() }
    }
}

/// Press-and-hold on one modifier key. A key pressed meanwhile means a shortcut, not dictation.
struct HoldKey: Equatable {
    enum Key: String, Codable, CaseIterable { case off = "Off", rightOption = "Right ⌥", rightCommand = "Right ⌘", fn = "Fn"
        var code: Int { switch self { case .off: -1; case .rightOption: kVK_RightOption; case .rightCommand: kVK_RightCommand; case .fn: kVK_Function } }
        var flag: CGEventFlags { switch self { case .rightOption: .maskAlternate; case .rightCommand: .maskCommand; case .fn: .maskSecondaryFn; case .off: [] } } }
    enum Action: Equatable { case none, arm, finish, abort }
    private(set) var down = false
    mutating func feed(_ type: CGEventType, code: Int, flags: CGEventFlags, key: Key) -> Action {
        if type == .keyDown { if down { down = false; return .abort }; return .none }
        guard type == .flagsChanged, key != .off else { return .none }
        if code != key.code { if down { down = false; return .abort }; return .none }
        if flags.contains(key.flag), !down { down = true; return .arm }
        if !flags.contains(key.flag), down { down = false; return .finish }
        return .none
    }
}

@MainActor final class VoiceFeature: Feature {
    enum Phase: Equatable { case idle, preparing, listening, finishing }
    @Setting("voice-transcribe.locale") var localeID = Locale.current.identifier
    @Setting("voice-transcribe.hold") var hold = HoldKey.Key.off
    @Setting("voice-transcribe.insert") var insert = true
    @Setting("voice-transcribe.clean") var clean = false
    @Setting("voice-transcribe.prompt") var cleanPrompt = "Clean up this dictated text: remove filler words and false starts, fix punctuation and obvious mishearings. Keep the wording and language. Reply with the text only."
    @Setting("voice-transcribe.holdDelay") var holdDelay = 0.25
    @Setting("voice-transcribe.atTop") var atTop = false
    @Setting("voice-transcribe.sounds") var sounds = false
    @Setting("voice-transcribe.trailingSpace") var trailingSpace = false
    @Setting("voice-transcribe.showText") var showText = true
    @Setting("voice-transcribe.copyFile") var copyFile = false
    @Setting("voice-transcribe.temperature") var temperature = -1.0
    @Setting("voice-transcribe.maxTokens") var maxTokens = 0
    @Published private(set) var phase = Phase.idle
    @Published private(set) var transcript = TranscriptText()
    @Published private(set) var levels = [Float](repeating: 0, count: 36)
    @Published private(set) var status = ""
    @Published private(set) var fileResult: String?
    @Published private(set) var fileBusy = false
    private var engine: DictationEngine?, work: Task<Void, Never>?, fileTask: Task<Void, Never>?, token: UUID?, holdState = HoldKey(), armed: DispatchWorkItem?, stopWhenReady = false
    private let panel = PanelHost(closesOnBlur: false), filePanel = PanelHost(closesOnBlur: false)
    init() { super.init(FeatureInfo(id: "voice-transcribe", title: "Dictation", summary: "Speak and have the text typed into any app. Also transcribes audio and video files. Speech is recognised on this Mac.", icon: "waveform", category: .ai, permissions: [.microphone, .accessibility], keywords: ["voice", "speech", "transcribe", "whisper"], limitations: "Apple's language model is downloaded the first time. On macOS 15 the older recogniser is used, which also needs Speech Recognition access. The optional clean-up sends the text to your AI provider. In password fields the text is only copied.")) }
    override var requiredPermissions: [Permission] { if #available(macOS 26, *) { return info.permissions }; return info.permissions + [.speech] }
    override func start() throws { try listenForHold() }
    override func stop() { EventHub.shared.remove(token); token = nil; armed?.cancel(); armed = nil; cancel(); fileTask?.cancel(); filePanel.close() }
    func listenForHold() throws {
        EventHub.shared.remove(token); token = nil; holdState = HoldKey(); guard hold != .off else { return }
        token = try EventHub.shared.add([.flagsChanged, .keyDown], priority: -5) { [weak self] t, e in self?.held(t, e); return .pass }
    }
    private func held(_ t: CGEventType, _ e: CGEvent) {
        switch holdState.feed(t, code: Int(e.getIntegerValueField(.keyboardEventKeycode)), flags: e.flags, key: hold) {
        case .arm: let w = DispatchWorkItem { [weak self] in self?.armed = nil; self?.begin() }; armed = w; DispatchQueue.main.asyncAfter(deadline: .now() + holdDelay.clamped(to: 0...1.5), execute: w)
        case .finish: if let a = armed { a.cancel(); armed = nil } else { end() }
        case .abort: armed?.cancel(); armed = nil; if phase != .idle { cancel() }
        case .none: break
        }
    }
    private var locale: Locale { Locale(identifier: localeID) }
    func toggle() { phase == .idle ? begin() : end() }
    func begin() {
        guard phase == .idle, !Settings.isTesting else { return }
        phase = .preparing; transcript = .init(); levels = levels.map { _ in 0 }; status = "Getting ready…"; stopWhenReady = false
        if sounds { NSSound(named: "Tink")?.play() }
        if let f = NSScreen.underMouse?.visibleFrame { let h: CGFloat = showText ? 110 : 64; panel.show(CGSize(width: 380, height: h), at: CGPoint(x: f.midX - 190, y: atTop ? f.maxY - h - 40 : f.minY + 80), key: false) { DictationPanel(f: self) } }
        let l = locale
        let onLevel: @MainActor (Float) -> Void = { [weak self] in self?.levels.removeFirst(); self?.levels.append($0) }
        let onText: @MainActor (TranscriptText) -> Void = { [weak self] in self?.transcript = $0 }, onStatus: @MainActor (String) -> Void = { [weak self] in self?.status = $0 }
        work = Task {
            do {
                var e: DictationEngine = RecognizerEngine()
                if #available(macOS 26, *), SpeechTranscriber.isAvailable, await SpeechTranscriber.supportedLocale(equivalentTo: l) != nil { e = AnalyzerEngine() }
                engine = e
                try await e.start(locale: l, level: onLevel, text: onText, status: onStatus)
                guard !Task.isCancelled else { await e.cancel(); return }
                phase = .listening; status = "Listening"; if stopWhenReady { end() }
            } catch { await engine?.cancel(); guard !Task.isCancelled else { return }; finishUp(); Toast.show("Dictation: \(error.localizedDescription)", icon: "mic.slash") }
        }
    }
    func end() {
        if phase == .preparing { stopWhenReady = true; return }
        guard phase == .listening, let e = engine else { return }; phase = .finishing; status = "Finishing…"
        work = Task {
            do {
                var t = try await e.finish()
                if clean, !t.isEmpty { status = "Cleaning up…"; do { t = try await AISettings.shared.client(AIOptions(maxTokens: maxTokens, temperature: temperature)).ask(cleanPrompt + "\n\n<text>\n\(t)\n</text>").trimmed } catch { if !Task.isCancelled { Toast.show("Clean-up failed, the raw text is used", icon: "exclamationmark.triangle") } } }
                guard !Task.isCancelled else { return }; finishUp()
                if sounds { NSSound(named: "Pop")?.play() }
                if trailingSpace, !t.isEmpty, !t.hasSuffix(" ") { t += " " }
                if t.isEmpty { Toast.show("Nothing was heard", icon: "mic.slash") } else if insert, !TextBridge.isSecureInput { await TextBridge.insert(t) } else { LauncherSources.copy(t, "Dictation copied") }
            } catch { if !Task.isCancelled { let t = transcript.all; finishUp(); if t.isEmpty { Toast.show("Dictation: \(error.localizedDescription)", icon: "mic.slash") } else { LauncherSources.copy(t, "Dictation ended early; the text was copied") } } }
        }
    }
    func cancel() { work?.cancel(); work = nil; if let e = engine { Task { await e.cancel() } }; finishUp() }
    private func finishUp() { engine = nil; phase = .idle; panel.close() }

    static func audio(from u: URL) async throws -> (URL, temporary: Bool) {
        if (try? AVAudioFile(forReading: u)) != nil { return (u, false) }
        let a = AVURLAsset(url: u); guard try await !a.loadTracks(withMediaType: .audio).isEmpty, let x = AVAssetExportSession(asset: a, presetName: AVAssetExportPresetAppleM4A) else { throw FeatureError("“\(u.lastPathComponent)” has no sound that can be read") }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).m4a"); try await x.export(to: out, as: .m4a); return (out, true)
    }
    func transcribe(_ u: URL) {
        guard !fileBusy else { return }; fileBusy = true; fileResult = nil; status = "Reading \(u.lastPathComponent)…"; let l = locale
        fileTask = Task {
            defer { fileBusy = false }
            do {
                let (a, temp) = try await Self.audio(from: u); defer { if temp { try? FileManager.default.removeItem(at: a) } }
                if #available(macOS 26, *), SpeechTranscriber.isAvailable, await SpeechTranscriber.supportedLocale(equivalentTo: l) != nil { fileResult = try await AnalyzerEngine.transcribe(a, locale: l) { self.status = $0 } }
                else { guard Permissions.shared.isGranted(.speech) else { Permissions.shared.request(.speech); throw FeatureError("Allow Speech Recognition and try again") }; fileResult = try await RecognizerEngine.transcribe(a, locale: l) }
                status = fileResult?.isEmpty == false ? "Done" : "No speech found"
                if copyFile, let r = fileResult, !r.isEmpty { NSPasteboard.general.copyText(r); status = "Done, copied" }
            } catch { status = Task.isCancelled ? "Stopped" : error.localizedDescription }
        }
    }
    func stopFile() { fileTask?.cancel() }
    func showFile() { filePanel.show(CGSize(width: 480, height: 380)) { TranscribePanel(f: self, close: { [weak self] in self?.filePanel.close() }) } }
    override var commands: [QoLCommand] { [QoLCommand(id: "voice-transcribe.toggle", title: "Start or Stop Dictation", icon: "mic") { [weak self] in self?.toggle() }, QoLCommand(id: "voice-transcribe.file", title: "Transcribe Audio or Video File", icon: "waveform") { [weak self] in self?.showFile() }] }
    override var settingsView: AnyView? { AnyView(VoiceSettings(f: self)) }
}
struct Waveform: View { let levels: [Float]
    var body: some View { HStack(spacing: 3) { ForEach(Array(levels.enumerated()), id: \.offset) { _, l in Capsule().fill(Color.accentColor.gradient).frame(width: 4, height: 4 + CGFloat(l) * 30) } }.frame(height: 36).animation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .linear(duration: 0.08), value: levels).accessibilityHidden(true) } }
struct DictationPanel: View {
    @ObservedObject var f: VoiceFeature
    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                IconTile("mic.fill", color: f.phase == .listening ? .red : .gray, size: 30).symbolEffect(.pulse, isActive: f.phase == .listening)
                if f.phase == .listening { Waveform(levels: f.levels).transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .leading))) } else { Text(f.status).font(.callout).contentTransition(.opacity); ProgressView().controlSize(.small) }
                Spacer()
                HStack(spacing: 6) {
                    Button { f.cancel() } label: { Image(systemName: "xmark").font(.system(size: 12, weight: .bold)).frame(width: 14, height: 14) }.glassButtonStyle().buttonBorderShape(.circle).help("Cancel").accessibilityLabel("Cancel")
                    Button { f.end() } label: { Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).frame(width: 14, height: 14) }.glassButtonStyle(prominent: true).buttonBorderShape(.circle).help("Finish").accessibilityLabel("Finish")
                }.glassGroup(spacing: 6)
            }
            if f.showText { Text(f.transcript.all.isEmpty ? (f.phase == .listening ? "Speak now" : " ") : String(f.transcript.all.suffix(140))).font(.callout).foregroundStyle(f.transcript.all.isEmpty ? .secondary : .primary).lineLimit(2, reservesSpace: true).truncationMode(.head).frame(maxWidth: .infinity, alignment: .leading) }
        }.padding(.horizontal, 16).padding(.vertical, 12).springAnimation(value: f.phase == .listening)
    }
}
struct TranscribePanel: View {
    @ObservedObject var f: VoiceFeature; let close: () -> Void
    @State private var over = false
    var body: some View {
        VStack(spacing: 10) {
            PanelHeader(title: "Transcribe", symbol: "waveform", color: .orange) { CloseButton(action: close).keyboardShortcut(.cancelAction) }
            DropZone(text: "Drop an audio or video file, or click to choose", icon: "waveform", over: over).frame(height: 90).onFileDrop($over) { if let u = $0.first { f.transcribe(u) } }.onTapGesture { if let u = pickFiles(multiple: false).first { f.transcribe(u) } }
            if f.fileBusy || !f.status.isEmpty { HStack { if f.fileBusy { ProgressView().controlSize(.small) } else { Image(systemName: f.fileResult?.isEmpty == false ? "checkmark.circle.fill" : "info.circle").symbolRenderingMode(.hierarchical).foregroundStyle(f.fileResult?.isEmpty == false ? .green : .secondary).symbolEffect(.bounce, value: f.fileResult != nil).transition(.scale.combined(with: .opacity)) }; Text(f.status).font(.caption).foregroundStyle(.secondary).lineLimit(2); Spacer(); if f.fileBusy { Button("Stop", systemImage: "stop.fill") { f.stopFile() }.glassButtonStyle().controlSize(.small) } }.transition(.opacity) }
            ScrollView { Text(f.fileResult ?? "").textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(10) }.glassWell()
            HStack { Spacer(); Button("Copy", systemImage: "doc.on.doc") { LauncherSources.copy(f.fileResult ?? "") }.glassButtonStyle(prominent: true) }.disabled(f.fileResult?.isEmpty != false)
        }.padding(16).springAnimation(value: f.fileBusy)
    }
}
struct VoiceSettings: View {
    @ObservedObject var f: VoiceFeature
    @State private var locales: [Locale] = []
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Dictation", footer: "Set a shortcut to start and stop, or hold one key while you speak.") {
                SettingsRow("Language") { Picker("Language", selection: $f.localeID) { if !locales.contains(where: { $0.identifier == f.localeID }) { Text(Locale.current.localizedString(forIdentifier: f.localeID) ?? f.localeID).tag(f.localeID) }; ForEach(locales, id: \.identifier) { Text(Locale.current.localizedString(forIdentifier: $0.identifier) ?? $0.identifier).tag($0.identifier) } }.frame(width: 220) }
                SettingsRow("Hold to speak") { Picker("Hold", selection: $f.hold) { ForEach(HoldKey.Key.allCases, id: \.self) { Text($0.rawValue) } }.frame(width: 130).onChange(of: f.hold) { if f.isRunning { do { try f.listenForHold() } catch { f.fail(error.localizedDescription) } } } }
                Toggle("Type the text into the app in front", isOn: $f.insert)
                Toggle("Add a space after the text", isOn: $f.trailingSpace)
                SliderRow("Hold before listening", value: $f.holdDelay, in: 0...1) { "\(Int($0 * 1000)) ms" }
            }
            SettingsGroup("While listening") {
                SettingsRow("Window position") { GlassTabs(items: [false, true], selection: $f.atTop, title: { $0 ? "Top" : "Bottom" }, icon: { $0 ? "arrow.up.to.line" : "arrow.down.to.line" }).accessibilityLabel("Window position") }
                Toggle("Show the words as they are recognised", isOn: $f.showText)
                Toggle("Play a sound when listening starts and ends", isOn: $f.sounds)
            }
            SettingsGroup("Files", footer: "Drop an audio or video file to get its text.") { Toggle("Copy each file's transcript", isOn: $f.copyFile); Button("Transcribe a File…", systemImage: "waveform") { f.showFile() }.glassButtonStyle().disabled(!f.isRunning) }
            SettingsGroup("Clean up with AI", footer: "Sends the dictated text to the provider chosen in AI Chat.") { Toggle("Remove filler words and fix punctuation", isOn: $f.clean); if f.clean { TextEditor(text: $f.cleanPrompt).font(.callout).scrollContentBackground(.hidden).padding(6).frame(height: 60).glassWell() } }
            if f.clean { AIRequestSettings(temperature: $f.temperature, maxTokens: $f.maxTokens, provider: AISettings.shared.provider) }
        }.task { if #available(macOS 26, *) { locales = await SpeechTranscriber.supportedLocales } else { locales = SFSpeechRecognizer.supportedLocales().map { $0 } }; locales.sort { (Locale.current.localizedString(forIdentifier: $0.identifier) ?? "") < (Locale.current.localizedString(forIdentifier: $1.identifier) ?? "") } }
    }
}
