import Foundation
import Darwin

/// A process attached to its own pseudo terminal.
final class PTYProcess: @unchecked Sendable {
    let pid: pid_t
    private let master: Int32
    private let source: DispatchSourceRead
    private let exit: DispatchSourceProcess
    private let queue = DispatchQueue(label: "qol.notch.pty")
    private var closed = false

    /// Callbacks arrive on a private queue.
    init(path: String, args: [String], env: [String: String], cwd: String, columns: UInt16 = 90, rows: UInt16 = 24,
         output: @escaping @Sendable (Data) -> Void, ended: @escaping @Sendable (Int32) -> Void) throws {
        guard access(path, X_OK) == 0 else { throw POSIXError(.ENOENT) }
        var size = winsize(ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0)
        // Everything the child needs is prepared before forking: between fork and exec only plain system calls are safe.
        var argv = ([path] + args).map { strdup($0) } + [nil], envp = env.map { strdup("\($0)=\($1)") } + [nil]
        let file = strdup(path), dir = strdup(cwd), fds = min(getdtablesize(), 4096)
        defer { argv.forEach { free($0) }; envp.forEach { free($0) }; free(file); free(dir) }
        var none = sigset_t(); sigemptyset(&none)
        var m: Int32 = -1
        // posix_spawn cannot give the child a controlling terminal, and without one Control-C does nothing.
        let child = argv.withUnsafeMutableBufferPointer { a in envp.withUnsafeMutableBufferPointer { e -> pid_t in
            let pid = forkpty(&m, nil, nil, &size)
            if pid == 0 {
                sigprocmask(SIG_SETMASK, &none, nil)
                var s: Int32 = 1; while s < 32 { signal(s, SIG_DFL); s += 1 }
                var f: Int32 = 3; while f < fds { close(f); f += 1 }
                _ = chdir(dir)
                execve(file, a.baseAddress, e.baseAddress)
                _exit(127)
            }
            return pid
        } }
        guard child > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EAGAIN) }
        _ = fcntl(m, F_SETFD, FD_CLOEXEC)
        _ = fcntl(m, F_SETFL, O_NONBLOCK)
        pid = child; master = m
        source = DispatchSource.makeReadSource(fileDescriptor: m, queue: queue)
        exit = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: queue)
        let src = source
        source.setEventHandler {
            var buf = [UInt8](repeating: 0, count: 16384)
            let n = read(m, &buf, buf.count)
            if n > 0 { output(Data(buf[0..<n])) } else if n == 0 || (errno != EAGAIN && errno != EINTR) { src.cancel() }
        }
        source.setCancelHandler { Darwin.close(m) }
        // Keeps itself alive until the child is gone, so that it is always reaped. `cancel` breaks the cycle.
        exit.setEventHandler { [self] in
            var status: Int32 = 0
            waitpid(child, &status, 0)
            exit.cancel(); markClosed()
            ended(status & 0x7F == 0 ? (status >> 8) & 0xFF : 128 + (status & 0x7F))
        }
        source.resume(); exit.resume()
    }
    private func markClosed() { closed = true; queue.asyncAfter(deadline: .now() + 0.2) { [source] in source.cancel() } }

    func write(_ d: Data) {
        queue.async { [self] in
            guard !closed, !source.isCancelled else { return }
            var rest = d[...], tries = 0
            while !rest.isEmpty, tries < 200 {
                let n = rest.withUnsafeBytes { Darwin.write(master, $0.baseAddress, $0.count) }
                if n > 0 { rest = rest.dropFirst(n) } else if errno == EAGAIN { tries += 1; usleep(2000) } else { return }
            }
        }
    }
    /// Hangs up like closing a terminal window; stubborn processes are killed shortly after.
    func terminate() {
        queue.async { [self] in
            guard !closed else { return }
            kill(-pid, SIGHUP); kill(pid, SIGHUP)
            queue.asyncAfter(deadline: .now() + 1) { [self] in if !closed { kill(-pid, SIGKILL); kill(pid, SIGKILL) } }
        }
    }
}

/// Text with ANSI colours in a growing list of lines. Understands what ordinary commands print; not a full screen emulator.
struct TerminalBuffer {
    struct Style: Equatable { var color: Int?; var rgb: UInt32?; var bold = false, dim = false, underline = false, inverse = false }
    struct Cell: Equatable { var char: Character; var style: Style }
    private(set) var lines: [[Cell]] = [[]]
    private(set) var row = 0, col = 0
    private(set) var title = ""
    var limit = 2000
    private var style = Style()
    private var pending = Data()
    private enum State { case text, esc, csi(String), osc(String), oscEsc(String), skip }
    private var state = State.text

    mutating func clear() { lines = [[]]; row = 0; col = 0 }
    mutating func feed(_ d: Data) {
        pending.append(d)
        // Keep an incomplete UTF-8 character for the next chunk.
        var cut = pending.count
        for back in 1...4 where pending.count >= back {
            let b = pending[pending.index(pending.endIndex, offsetBy: -back)]
            if b & 0xC0 == 0x80 { continue }
            let need = b >= 0xF0 ? 4 : b >= 0xE0 ? 3 : b >= 0xC0 ? 2 : 1
            if need > back { cut = pending.count - back }
            break
        }
        let text = String(decoding: pending.prefix(cut), as: UTF8.self)
        pending = Data(pending.dropFirst(cut))
        for u in text.unicodeScalars { put(u) }
    }
    private mutating func put(_ u: Unicode.Scalar) {
        switch state {
        case .text:
            switch u.value {
            case 0x1B: state = .esc
            case 0x0A: row += 1; col = 0; while row >= lines.count { lines.append([]) }; trim()
            case 0x0D: col = 0
            case 0x08: col = max(0, col - 1)
            case 0x09: let n = 8 - col % 8; for _ in 0..<n { write(" ") }
            case 0..<0x20, 0x7F: break
            default:
                if u.properties.isGraphemeExtend || u.value == 0x200D || (col > 0 && joins(u)) { combine(u) } else { write(Character(u)) }
            }
        case .esc:
            switch u { case "[": state = .csi(""); case "]": state = .osc(""); case "(", ")", "#": state = .skip; default: state = .text }
        case .skip: state = .text
        case .csi(let s):
            if (0x40...0x7E).contains(u.value) { state = .text; run(s, u) } else if s.count < 64 { state = .csi(s + String(u)) } else { state = .text }
        case .osc(let s):
            if u.value == 7 { state = .text; osc(s) } else if u.value == 0x1B { state = .oscEsc(s) } else if s.count < 4096 { state = .osc(s + String(u)) }
        case .oscEsc(let s): state = .text; osc(s)
        }
    }
    private func joins(_ u: Unicode.Scalar) -> Bool {
        guard lines[row].indices.contains(col - 1) else { return false }
        return lines[row][col - 1].char.unicodeScalars.last?.value == 0x200D || (0x1F3FB...0x1F3FF).contains(u.value)
    }
    private mutating func combine(_ u: Unicode.Scalar) {
        guard col > 0, lines[row].indices.contains(col - 1) else { return }
        var s = String(lines[row][col - 1].char); s.unicodeScalars.append(u)
        if s.count == 1 { lines[row][col - 1].char = Character(s) }
    }
    private mutating func write(_ c: Character) {
        while lines[row].count < col { lines[row].append(Cell(char: " ", style: Style())) }
        let cell = Cell(char: c, style: style)
        if col < lines[row].count { lines[row][col] = cell } else { lines[row].append(cell) }
        col += 1
    }
    private mutating func trim() { let extra = lines.count - limit; if extra > 0 { lines.removeFirst(extra); row = max(0, row - extra) } }
    private mutating func osc(_ s: String) { if s.hasPrefix("0;") || s.hasPrefix("2;") { title = String(s.dropFirst(2)) } }

    private mutating func run(_ p: String, _ f: Unicode.Scalar) {
        guard p.first != "?", p.first != ">" else { return }
        let n = p.split(whereSeparator: { $0 == ";" || $0 == ":" }, omittingEmpty: false).map { Int($0) ?? 0 }
        let first = min(max(1, n.first ?? 1), 500)
        switch f {
        case "m": sgr(n.isEmpty ? [0] : n)
        case "A": row = max(0, row - first)
        case "B": row = min(lines.count - 1, row + first)
        case "C": col += first
        case "D": col = max(0, col - first)
        case "G": col = first - 1
        case "K":
            switch n.first ?? 0 {
            case 0: if lines[row].count > col { lines[row].removeSubrange(col...) }
            case 1: for i in 0..<min(col + 1, lines[row].count) { lines[row][i] = Cell(char: " ", style: Style()) }
            default: lines[row] = []
            }
        case "J":
            if (n.first ?? 0) >= 2 { clear() } else if (n.first ?? 0) == 0 { if lines[row].count > col { lines[row].removeSubrange(col...) }; lines.removeSubrange((row + 1)...) }
        case "P": if lines[row].count > col { lines[row].removeSubrange(col..<min(lines[row].count, col + first)) }
        default: break
        }
    }
    private mutating func sgr(_ n: [Int]) {
        var i = 0
        while i < n.count {
            let c = n[i]
            switch c {
            case 0: style = Style()
            case 1: style.bold = true
            case 2: style.dim = true
            case 4: style.underline = true
            case 7: style.inverse = true
            case 22: style.bold = false; style.dim = false
            case 24: style.underline = false
            case 27: style.inverse = false
            case 30...37: style.color = c - 30; style.rgb = nil
            case 90...97: style.color = c - 90 + 8; style.rgb = nil
            case 39: style.color = nil; style.rgb = nil
            case 38, 48:
                // 256 colours and true colour; backgrounds are read past and ignored.
                if i + 2 < n.count, n[i + 1] == 5 { if c == 38 { style.color = min(255, max(0, n[i + 2])); style.rgb = nil }; i += 2 }
                else if i + 4 < n.count, n[i + 1] == 2 { if c == 38 { style.rgb = n[(i + 2)...(i + 4)].reduce(0) { $0 << 8 | UInt32(min(255, max(0, $1))) }; style.color = nil }; i += 4 }
            default: break
            }
            i += 1
        }
    }
    /// 0xRRGGBB of an xterm palette entry, tuned for a black background.
    static func rgb(_ i: Int) -> UInt32 {
        let base: [UInt32] = [0x6B6B6B, 0xFF6B68, 0x5FDB86, 0xFFD75E, 0x6FB1FF, 0xD49BFF, 0x62D9D9, 0xE6E6E6, 0x8C8C8C, 0xFF8F8C, 0x8AF0A8, 0xFFE58A, 0x9BCBFF, 0xE4BFFF, 0x97F0F0, 0xFFFFFF]
        if i < 16 { return base[max(0, i)] }
        if i >= 232 { let v = UInt32(8 + (min(i, 255) - 232) * 10); return v << 16 | v << 8 | v }
        let n = i - 16, l: [UInt32] = [0, 95, 135, 175, 215, 255]
        return l[n / 36] << 16 | l[n / 6 % 6] << 8 | l[n % 6]
    }
    func text(_ r: Int) -> String { String(lines[r].map(\.char)) }
}
private extension String { func split(whereSeparator f: (Character) -> Bool, omittingEmpty: Bool) -> [Substring] { split(omittingEmptySubsequences: omittingEmpty, whereSeparator: f) } }
