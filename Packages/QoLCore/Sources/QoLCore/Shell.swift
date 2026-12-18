import Foundation
import AppKit

public struct ShellResult: Sendable {
    public let status: Int32, stdout: String, stderr: String
    public var ok: Bool { status == 0 }
}

/// Subprocesses. Always pass arguments as an array; never build `sh -c` strings from user data.
public enum Shell {
    public static func run(_ path: String, _ args: [String] = [], input: String? = nil, timeout: TimeInterval = 60) async -> ShellResult {
        await withCheckedContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async { c.resume(returning: runSync(path, args, input: input, timeout: timeout)) }
        }
    }
    private final class Box: @unchecked Sendable { var d = Data() }
    /// Blocks. Never call on the main thread.
    public static func runSync(_ path: String, _ args: [String] = [], input: String? = nil, timeout: TimeInterval = 60) -> ShellResult {
        let p = Process(), out = Pipe(), err = Pipe()
        p.executableURL = URL(fileURLWithPath: path); p.arguments = args
        p.standardOutput = out; p.standardError = err
        let inp = input.map { _ in Pipe() }
        p.standardInput = inp ?? FileHandle.nullDevice
        do { try p.run() } catch { return ShellResult(status: -1, stdout: "", stderr: error.localizedDescription) }
        // Readers and the timeout start before stdin is written: a child that answers while it reads (cat, osascript)
        // would otherwise fill its stdout pipe and block, while we block writing its stdin.
        let o = Box(), e = Box(), g = DispatchGroup()
        for (pipe, box) in [(out, o), (err, e)] {
            g.enter(); DispatchQueue.global().async { box.d = pipe.fileHandleForReading.readDataToEndOfFile(); g.leave() }
        }
        let pid = p.processIdentifier
        let killer = DispatchWorkItem {
            guard p.isRunning else { return }
            p.terminate()
            // A child that ignores SIGTERM would otherwise hang this call forever.
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if p.isRunning { kill(pid, SIGKILL) } }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        if let input, let inp {
            let w = inp.fileHandleForWriting
            // A child that exits without reading all of its input must not kill this app with SIGPIPE.
            _ = fcntl(w.fileDescriptor, F_SETNOSIGPIPE, 1)
            try? w.write(contentsOf: Data(input.utf8)); try? w.close()
        }
        p.waitUntilExit(); killer.cancel(); g.wait()
        return ShellResult(status: p.terminationStatus, stdout: String(decoding: o.d, as: UTF8.self), stderr: String(decoding: e.d, as: UTF8.self))
    }

    /// Single-quote for a POSIX shell.
    public static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    /// Escape for an AppleScript string literal.
    public static func appleScriptQuote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
    /// Runs as root after macOS shows its own password dialog. Arguments are quoted for you.
    public static func runAsAdmin(_ commands: [[String]], prompt: String) async -> ShellResult {
        guard !Settings.isTesting else { return ShellResult(status: -1, stdout: "", stderr: "disabled in tests") }
        let cmd = commands.map { $0.map(quote).joined(separator: " ") }.joined(separator: " && ")
        return await appleScript("do shell script \(appleScriptQuote(cmd)) with prompt \(appleScriptQuote(prompt)) with administrator privileges", timeout: 300)
    }
    public static func appleScript(_ source: String, timeout: TimeInterval = 20) async -> ShellResult {
        guard !Settings.isTesting else { return ShellResult(status: -1, stdout: "", stderr: "disabled in tests") }
        return await run("/usr/bin/osascript", ["-"], input: source, timeout: timeout)
    }
}

/// The only way features may remove files. Moves to the Trash and refuses protected locations.
public enum SafeFiles {
    private static let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
    /// Why `url` must not be removed, or nil if it may be.
    public static func refusal(for url: URL) -> String? {
        // Resolve the parent only: deleting a symlink removes the link, not its target.
        let p = url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent).standardizedFileURL.path
        let exact = Set(["/", "/Applications", "/Library", "/Users", "/Volumes", "/opt", "/private", "/tmp", "/private/tmp", "/private/var", home])
            .union(["Desktop", "Documents", "Downloads", "Library", "Movies", "Music", "Pictures", "Public", "Applications", ".ssh", ".config",
                    "Library/Application Support", "Library/Caches", "Library/Preferences", "Library/Containers", "Library/Group Containers",
                    "Library/Logs", "Library/LaunchAgents", "Library/Developer", "Library/Saved Application State"].map { "\(home)/\($0)" })
        if exact.contains(p) { return "\(p) is a protected folder" }
        for root in ["/System", "/bin", "/sbin", "/usr", "/etc", "/dev", "/private/etc", "/private/var/db", "/private/var/vm", "/cores",
                     "\(home)/Library/Keychains", "\(home)/Library/Mobile Documents", "\(home)/Library/CloudStorage", "\(home)/.ssh",
                     "\(home)/Library/Mail", "\(home)/Library/Messages", "\(home)/Library/Photos"]
        where p == root || p.hasPrefix(root + "/") { return "\(root) is protected" }
        if url.pathComponents.count < 3 { return "Path is too short to be safe" }
        return nil
    }
    public struct Outcome: Sendable { public var removed: [URL] = []; public var failed: [(URL, String)] = []; public init() {} }
    /// Moves to Trash. There is deliberately no permanent-delete API.
    @discardableResult
    public static func trash(_ urls: [URL]) -> Outcome {
        var o = Outcome()
        for u in urls {
            if let r = refusal(for: u) { o.failed.append((u, r)); continue }
            do { try FileManager.default.trashItem(at: u, resultingItemURL: nil); o.removed.append(u); Log.info("trashed \(u.path)") }
            catch { o.failed.append((u, error.localizedDescription)) }
        }
        return o
    }
    /// Allocated size. Does not follow symlinks. Call off the main thread.
    public static func size(of url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        guard let v = try? url.resourceValues(forKeys: keys), v.isSymbolicLink != true else { return 0 }
        if v.isDirectory != true { return Int64(v.totalFileAllocatedSize ?? 0) }
        var sum: Int64 = 0
        let en = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys), options: [], errorHandler: { _, _ in true })
        while let f = en?.nextObject() as? URL {
            if let v = try? f.resourceValues(forKeys: keys), v.isRegularFile == true { sum += Int64(v.totalFileAllocatedSize ?? 0) }
        }
        return sum
    }
}
public extension Int64 { var fileSize: String { ByteCountFormatter.string(fromByteCount: self, countStyle: .file) } }
