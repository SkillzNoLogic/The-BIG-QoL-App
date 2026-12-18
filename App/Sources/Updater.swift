import AppKit
import CryptoKit
import QoLCore

/// Checks GitHub Releases for a newer build, verifies it and installs it in place. Contacts only api.github.com and github.com.
@MainActor final class Updater: ObservableObject {
    static let shared = Updater()
    static let repo = "SkillzNoLogic/The-BIG-QoL-App"

    enum Mode: String, Codable, CaseIterable { case ask, install
        var title: String { self == .ask ? "Ask me" : "Install automatically" } }
    enum Phase: Equatable { case idle, checking, upToDate, available(String), downloading(Double), installing, failed(String) }

    @Setting("updates.automatic") var automatic = true { didSet { schedule() } }
    @Setting("updates.betas") var includeBetas = true
    @Setting("updates.mode") var mode = Mode.ask
    @Setting("updates.skipped") var skipped: String? = nil
    @Setting("updates.lastCheck") var lastCheck: Date? = nil
    @Published private(set) var phase = Phase.idle
    @Published private(set) var available: ReleaseInfo?
    private var timer: Timer?

    let current = AppVersion(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0") ?? AppVersion("0.0.0")!
    var currentText: String { current.description }

    /// Checks shortly after launch, then every six hours, while automatic checks are on.
    /// `afterAttempt`: an automatic check just ran. If it failed (offline, rate limited) the next try waits an hour,
    /// instead of retrying every 45 s, which would keep GitHub's rate limit exhausted.
    func schedule(afterAttempt: Bool = false) {
        timer?.invalidate(); timer = nil
        guard automatic, !Settings.isTesting else { return }
        let period: TimeInterval = 6 * 3600
        let since = lastCheck.map { Date().timeIntervalSince($0) } ?? .infinity
        let wait: TimeInterval = since > period || since < 0 ? (afterAttempt ? 3600 : 45) : max(60, period - since)
        timer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { Task { await self?.check(userInitiated: false); self?.schedule(afterAttempt: true) } }
        }
    }

    func check(userInitiated: Bool) async {
        if case .downloading = phase { return }; if phase == .installing { return }
        phase = .checking
        do {
            var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repo)/releases?per_page=20")!)
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            req.setValue("BigQoL-Updater", forHTTPHeaderField: "User-Agent")
            req.timeoutInterval = 20
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw FeatureError("GitHub answered \((resp as? HTTPURLResponse)?.statusCode ?? 0)") }
            let releases = try JSONDecoder().decode([ReleaseInfo].self, from: data)
            lastCheck = Date()
            // A version the user skipped is still offered when they check by hand.
            available = UpdatePicker.newest(releases, current: current, includeBetas: includeBetas, skipped: userInitiated ? nil : skipped)
            guard let r = available else { phase = .upToDate; return }
            phase = .available(r.version?.description ?? r.tag_name)
            if mode == .install && !userInitiated { await install(r) }
            else if !userInitiated { Toast.show("Update \(r.version?.description ?? r.tag_name) is available", icon: "arrow.down.circle") }
        } catch {
            phase = .failed("Could not check for updates: \(error.localizedDescription)")
        }
    }

    func skip() { if let r = available { skipped = r.tag_name; available = nil; phase = .idle } }

    /// Downloads, verifies the checksum and the app inside, swaps it into place and relaunches.
    func install(_ r: ReleaseInfo) async {
        guard let zip = r.zip, let sum = r.checksum else { phase = .failed("This release has no checksum, so it was not installed."); return }
        phase = .downloading(0)
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("BigQoL-update-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) } // our own temporary download, never the user's files
        do {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let (sumData, _) = try await URLSession.shared.data(from: sum.browser_download_url)
            guard let expected = UpdatePicker.parseChecksum(String(decoding: sumData, as: UTF8.self)) else { throw FeatureError("The checksum file is not valid") }
            let (tmp, _) = try await URLSession.shared.download(from: zip.browser_download_url, delegate: Progress { [weak self] p in
                // Progress arrives asynchronously and can land after the download ended: never overwrite a later phase,
                // or a stale `.downloading` would make every future check return early.
                Task { @MainActor in if let self, case .downloading = self.phase { self.phase = .downloading(p) } }
            })
            let file = work.appendingPathComponent("update.zip")
            try FileManager.default.moveItem(at: tmp, to: file)
            let actual = try await Task.detached { SHA256.hash(data: try Data(contentsOf: file, options: .mappedIfSafe)).map { String(format: "%02x", $0) }.joined() }.value
            guard actual == expected else { throw FeatureError("The download does not match its checksum, so it was not installed") }

            phase = .installing
            let out = work.appendingPathComponent("unzipped")
            let unzip = await Shell.run("/usr/bin/ditto", ["-x", "-k", file.path, out.path], timeout: 120)
            guard unzip.ok, let app = try FileManager.default.contentsOfDirectory(at: out, includingPropertiesForKeys: nil).first(where: { $0.pathExtension == "app" }) else { throw FeatureError("The download could not be unpacked") }
            let info = Bundle(url: app)?.infoDictionary
            guard info?["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier else { throw FeatureError("The download is not this app") }
            guard let v = (info?["CFBundleShortVersionString"] as? String).flatMap(AppVersion.init), v > current else { throw FeatureError("The download is not newer than this version") }
            let sig = await Shell.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path], timeout: 60)
            guard sig.ok else { throw FeatureError("The downloaded app's signature is broken") }

            try await swapIn(app)
        } catch {
            phase = .failed((error as? FeatureError)?.message ?? error.localizedDescription)
        }
    }

    /// Copies the new app next to this one, moves this one to the Trash, renames the new one into place, then restarts.
    private func swapIn(_ app: URL) async throws {
        let here = Bundle.main.bundleURL
        let folder = here.deletingLastPathComponent()
        let staging = folder.appendingPathComponent(".\(here.lastPathComponent).update")
        if FileManager.default.fileExists(atPath: staging.path) { _ = SafeFiles.trash([staging]) }
        let copy = await Shell.run("/usr/bin/ditto", [app.path, staging.path], timeout: 300)
        guard copy.ok else { throw FeatureError("Could not write to \(folder.path). Move the app to a folder you can change, such as Applications.") }
        // Move the current copy aside first (a rename in the same folder), so a failure can put it straight back.
        let backup = folder.appendingPathComponent(".\(here.lastPathComponent).old")
        if FileManager.default.fileExists(atPath: backup.path) { _ = SafeFiles.trash([backup]) }
        do { try FileManager.default.moveItem(at: here, to: backup) }
        catch { _ = SafeFiles.trash([staging]); throw FeatureError("The current copy could not be moved aside: \(error.localizedDescription)") }
        do { try FileManager.default.moveItem(at: staging, to: here) }
        catch {
            let restored = (try? FileManager.default.moveItem(at: backup, to: here)) != nil
            _ = SafeFiles.trash([staging])
            throw FeatureError(restored ? "The new copy could not be put in place: \(error.localizedDescription). Nothing was changed."
                                        : "The new copy could not be put in place: \(error.localizedDescription). The old copy is at \(backup.path).")
        }
        _ = SafeFiles.trash([backup])
        Settings.defaults.set(true, forKey: "updates.justInstalled")
        Permissions.shared.relaunch()
    }

    private final class Progress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let report: (Double) -> Void
        private var observation: NSKeyValueObservation?
        init(_ report: @escaping (Double) -> Void) { self.report = report }
        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
            observation = task.progress.observe(\.fractionCompleted) { [weak self] p, _ in self?.report(p.fractionCompleted) }
        }
    }
}
