import Foundation
import FanHelperCore

// qol-fan-helper: the root side of BIG QoL Fan Control.
//
//   --version            print the protocol version (no privileges needed)
//   --probe              read-only: print fans, limits, modes and the hottest chip temperature
//   --install <uid>      root, from /Library/PrivilegedHelperTools only: write the LaunchDaemon plist and load it
//   --uninstall          root: unload, return fans to automatic, remove the plist and this binary
//   --serve --uid <uid>  launchd only: accept commands from <uid> (and root) on the launchd-owned socket
//
// The command set is in FanHelperCore/FanProtocol.swift: set one fan's target within the SMC's own limits,
// return fans to automatic, ping, info. Every fan goes back to automatic when the client disconnects or goes
// quiet, when a chip reaches FanHelper.hardLimit, on SIGTERM/SIGINT/SIGHUP, and when the helper starts.

func fail(_ s: String, _ code: Int32 = 1) -> Never { FileHandle.standardError.write(Data((s + "\n").utf8)); exit(code) }
func log(_ s: String) { FileHandle.standardError.write(Data(("qol-fan-helper: " + s + "\n").utf8)) }
func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1e9 }  // keeps counting during sleep

/// Carries out FanActions on the SMC and reverts.
final class Fans {
    let smc: SMCPort, limits: [FanLimits], sensors: [String]
    init(_ smc: SMCPort) {
        self.smc = smc
        let n = min(FanHelper.maxFans, Int(smc.value("FNum") ?? 0))
        limits = (0..<n).map { FanLimits(min: smc.value("F\($0)Mn") ?? 0, max: smc.value("F\($0)Mx") ?? 0) }
        sensors = smc.keys().filter(ChipSensors.isCandidate)
    }
    var hottest: Double? { ChipSensors.hottest(sensors.compactMap { k in smc.value(k).map { (k, $0) } }) }
    var hasUnlock: Bool { smc.info("Ftst") != nil }

    /// Returns false when the SMC refused.
    func apply(_ a: FanAction) -> Bool {
        switch a {
        case let .setTarget(f, rpm):
            guard limits.indices.contains(f), limits[f].isSane, Double(rpm) >= limits[f].min, Double(rpm) <= limits[f].max else { return false }
            if hasUnlock, smc.value("Ftst") != 1, !smc.writeByte("Ftst", 1) { return false }
            if smc.value("F\(f)Md") != 1, !smc.writeByte("F\(f)Md", 1) { return false }
            return smc.writeFloat("F\(f)Tg", Float(rpm))
        case let .auto(f):
            guard limits.indices.contains(f) else { return false }
            var ok = smc.value("F\(f)Md") == 0 || smc.writeByte("F\(f)Md", 0)
            if hasUnlock, limits.indices.allSatisfy({ smc.value("F\($0)Md") == 0 }), smc.value("Ftst") != 0 { ok = smc.writeByte("Ftst", 0) && ok }
            return ok
        }
    }
    func held(_ f: Int) -> Bool { smc.value("F\(f)Md") == 1 }
    func revertAll(_ why: String) {
        let failed = limits.indices.filter { !apply(.auto(fan: $0)) }
        log("all fans automatic (\(why))" + (failed.isEmpty ? "" : "; SMC refused fan \(failed)"))
    }
}

func requireRoot() { guard getuid() == 0, geteuid() == 0 else { fail("must run as root", 77) } }
@discardableResult func launchctl(_ a: [String]) -> Int32 {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/launchctl"); p.arguments = a
    p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return -1 }; p.waitUntilExit(); return p.terminationStatus
}

func install(_ a: [String]) -> Never {
    requireRoot()
    guard a.count == 2, let uid = UInt32(a[1]), uid > 0 else { fail("--install needs the uid of the one user allowed to connect", 64) }
    // The plist must point at a root-owned copy, never at the app bundle.
    let me = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path
    guard me == FanHelper.binaryPath else { fail("run --install from \(FanHelper.binaryPath), not \(me)") }
    var st = stat(); guard stat(me, &st) == 0, st.st_uid == 0, st.st_mode & 0o022 == 0 else { fail("\(me) must be owned by root and not writable by others") }
    let plist: [String: Any] = [
        "Label": FanHelper.label,
        "ProgramArguments": [FanHelper.binaryPath, "--serve", "--uid", String(uid)],
        "RunAtLoad": true,                         // at boot: make sure every fan is automatic
        "KeepAlive": ["SuccessfulExit": false],    // a crash restarts it, and a restart resets the fans
        "Sockets": ["Listener": ["SockPathName": FanHelper.socketPath, "SockPathMode": 0o666]],  // access is checked per peer uid
        "ProcessType": "Interactive",
    ]
    guard let d = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) else { fail("plist") }
    let tmp = FanHelper.plistPath + ".new"
    guard FileManager.default.createFile(atPath: tmp, contents: d, attributes: [.posixPermissions: 0o644, .ownerAccountID: 0, .groupOwnerAccountID: 0]),
          rename(tmp, FanHelper.plistPath) == 0 else { unlink(tmp); fail("cannot write \(FanHelper.plistPath)") }
    launchctl(["bootout", "system/\(FanHelper.label)"])
    guard launchctl(["bootstrap", "system", FanHelper.plistPath]) == 0 else { fail("launchctl bootstrap failed") }
    print("installed"); exit(0)
}

func uninstall() -> Never {
    requireRoot()
    launchctl(["bootout", "system/\(FanHelper.label)"])   // the running helper reverts the fans on SIGTERM
    if let smc = SMCPort() { Fans(smc).revertAll("uninstall") }
    for p in [FanHelper.plistPath, FanHelper.socketPath, FanHelper.binaryPath] where FileManager.default.fileExists(atPath: p) {
        guard unlink(p) == 0 else { fail("cannot remove \(p)") }
    }
    print("removed"); exit(0)
}

// MARK: - Serving

nonisolated(unsafe) var stopSignal: Int32 = 0   // set from the signal handler, read by the loop

func serve(_ a: [String]) -> Never {
    requireRoot()
    guard a.count == 3, a[1] == "--uid", let allowed = uid_t(a[2]) else { fail("--serve --uid <uid>", 64) }
    for s in [SIGTERM, SIGINT, SIGHUP] { signal(s) { stopSignal = $0 } }
    signal(SIGPIPE, SIG_IGN)
    guard let smc = SMCPort() else { fail("SMC not available") }
    let fans = Fans(smc)
    fans.revertAll("start")
    guard let listener = launchdSocket() else { fail("not started by launchd (no Listener socket)") }

    var client: Int32 = -1, session: FanSession?, buffer = [UInt8](), idleSince = now(), lastTick = now()
    func drop(_ why: String) {
        if var s = session { s.end().forEach { _ = fans.apply($0) }; log("client gone (\(why)); fans automatic") }
        if client >= 0 { close(client) }; client = -1; session = nil; buffer = []; idleSince = now()
    }
    func send(_ s: String) { if client >= 0 { _ = (s + "\n").withCString { Darwin.write(client, $0, strlen($0)) } } }

    while true {
        if stopSignal != 0 { drop("signal \(stopSignal)"); fans.revertAll("signal"); exit(0) }
        if client < 0, now() - idleSince > FanHelper.idleExit { exit(0) }   // launchd starts it again on the next connection

        var p = [pollfd(fd: listener, events: Int16(POLLIN), revents: 0)]
        if client >= 0 { p.append(pollfd(fd: client, events: Int16(POLLIN), revents: 0)) }
        _ = poll(&p, nfds_t(p.count), 500)

        if p[0].revents & Int16(POLLIN) != 0 {
            let c = accept(listener, nil, nil)
            if c >= 0 {
                var u: uid_t = 0, g: gid_t = 0
                var one: Int32 = 1; setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                if getpeereid(c, &u, &g) != 0 || (u != allowed && u != 0) { _ = "ERR denied\n".withCString { Darwin.write(c, $0, strlen($0)) }; close(c); log("refused uid \(u)") }
                else if client >= 0 { _ = "ERR busy\n".withCString { Darwin.write(c, $0, strlen($0)) }; close(c) }
                else { client = c; session = FanSession(limits: fans.limits, now: now()) }
            }
        }
        if client >= 0, p.count > 1, p[1].revents & Int16(POLLIN | POLLHUP | POLLERR) != 0 {
            var chunk = [UInt8](repeating: 0, count: 256)
            let n = read(client, &chunk, chunk.count)
            if n <= 0 { drop("disconnected") } else {
                buffer += chunk.prefix(n)
                while client >= 0, let nl = buffer.firstIndex(of: 10) {
                    let line = String(decoding: buffer[..<nl], as: UTF8.self); buffer.removeSubrange(...nl)
                    guard var s = session else { break }
                    let r = s.handle(line, now: now()); session = s
                    var reply = r.reply
                    for a in r.actions where !fans.apply(a) {
                        reply = "ERR smc"; s.end().forEach { _ = fans.apply($0) }; session = s
                    }
                    if reply == "OK", case let .setTarget(f, _)? = r.actions.first { reply = fans.held(f) ? "OK held" : "OK not-held" }
                    send(reply)
                    if r.close { drop("bye") }
                }
                if buffer.count > FanHelper.maxLine + 1 { send("ERR syntax"); drop("line too long") }
            }
        }
        if now() - lastTick >= 1, var s = session {
            lastTick = now()
            let t = s.manual.isEmpty && !s.overheated ? nil : fans.hottest   // no SMC reads while nothing is manual
            let (actions, why) = s.tick(now: now(), hottest: t)
            session = s
            if let why { actions.forEach { _ = fans.apply($0) }; log("fans automatic: \(why)"); send("EVENT auto \(why)") }
        }
    }
}

/// The socket launchd created from the plist's Sockets/Listener. Resolved at run time: launch.h is not visible to Swift.
func launchdSocket() -> Int32? {
    typealias Activate = @convention(c) (UnsafePointer<CChar>, UnsafeMutablePointer<UnsafeMutablePointer<Int32>?>, UnsafeMutablePointer<Int>) -> Int32
    guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "launch_activate_socket") else { return nil }
    var fds: UnsafeMutablePointer<Int32>?, n = 0
    guard unsafeBitCast(sym, to: Activate.self)("Listener", &fds, &n) == 0, let fds, n > 0 else { return nil }
    defer { free(fds) }
    return fds[0]
}

// MARK: - Modes

let args = Array(CommandLine.arguments.dropFirst())
switch args.first {
case "--version": print(FanHelper.version); exit(0)
case "--probe":
    guard let smc = SMCPort() else { fail("SMC not available") }
    let f = Fans(smc)
    print("fans \(f.limits.count), unlock key Ftst \(f.hasUnlock ? "present" : "absent"), root \(getuid() == 0)")
    for (i, l) in f.limits.enumerated() {
        print("fan \(i): actual \(smc.value("F\(i)Ac").map { "\(Int($0))" } ?? "?") rpm, target \(smc.value("F\(i)Tg").map { "\(Int($0))" } ?? "?"), limits \(Int(l.min))–\(Int(l.max)) (\(l.isSane ? "usable" : "not usable")), mode \(smc.value("F\(i)Md").map { "\(Int($0))" } ?? "?")")
    }
    print("hottest chip sensor: \(f.hottest.map { String(format: "%.1f °C", $0) } ?? "unreadable") from \(f.sensors.count) keys")
    exit(0)
case "--install": install(args)
case "--uninstall": uninstall()
case "--serve": serve(args)
default: fail("usage: qol-fan-helper --version | --probe | --install <uid> | --uninstall | --serve --uid <uid>", 64)
}
