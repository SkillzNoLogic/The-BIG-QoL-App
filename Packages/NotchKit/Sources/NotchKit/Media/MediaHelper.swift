import Foundation
import QoLCore

/// Since macOS 15.4 MediaRemote answers only Apple-signed processes. `osascript` is one, so a small JavaScript
/// loop inside it reads the system-wide "now playing" item and prints a line whenever something changes.
/// It leaves when this app goes away, and after 20 minutes (then restarted) to keep its memory small.
@MainActor
final class MediaHelper {
    var onLine: ((String) -> Void)?
    var onUnavailable: (() -> Void)?
    private var process: Process?
    private var buffer = Data()
    private var wanted = false
    private var quickFailures = 0

    static let script = """
    ObjC.import('Foundation');
    ObjC.bindFunction('getppid', ['int', []]);
    function run() {
      $.NSBundle.bundleWithPath('/System/Library/PrivateFrameworks/MediaRemote.framework/').load;
      const R = $.NSClassFromString('MRNowPlayingRequest');
      const out = $.NSFileHandle.fileHandleWithStandardOutput;
      const say = o => out.writeData($(JSON.stringify(o) + '\\n').dataUsingEncoding(4));
      if (!R || (R.isNil && R.isNil())) { say({error: 'unavailable'}); return; }
      const K = 'kMRMediaRemoteNowPlayingInfo', parent = $.getppid();
      const val = (d, k) => { const v = d.objectForKey(K + k); return (!v || v.isNil()) ? null : v; };
      const js = v => v === null ? null : ObjC.unwrap(v);
      let last = '', lastTrack = null, artSent = false, artTries = 0;
      for (let i = 0; i < 1200 && $.getppid() === parent; i++) {
        let o = {};
        try {
          const item = R.localNowPlayingItem;
          const info = item && !item.isNil() ? item.nowPlayingInfo : null;
          if (info && !info.isNil()) {
            o.title = js(val(info, 'Title')); o.artist = js(val(info, 'Artist')); o.album = js(val(info, 'Album'));
            o.duration = js(val(info, 'Duration')); o.elapsed = js(val(info, 'ElapsedTime')); o.rate = js(val(info, 'PlaybackRate'));
            o.shuffle = js(val(info, 'ShuffleMode'));
            const t = val(info, 'Timestamp'); o.stamp = t === null ? null : t.timeIntervalSince1970;
            o.playing = !!R.localIsPlaying;
            try { const p = R.localNowPlayingPlayerPath; o.bundle = ObjC.unwrap(p.client.parentApplicationBundleIdentifier) || ObjC.unwrap(p.client.bundleIdentifier); } catch (e) {}
            const track = [o.title, o.artist, o.album].join('|');
            if (track !== lastTrack) { lastTrack = track; artSent = false; artTries = 0; }
            if (!artSent && artTries++ < 10) {
              const a = val(info, 'ArtworkData');
              if (a !== null && a.length < 6000000) { o.art = ObjC.unwrap(a.base64EncodedStringWithOptions(0)); artSent = true; last = ''; }
            }
          } else { lastTrack = null; }
        } catch (e) { o = {}; }
        const key = JSON.stringify(o);
        if (key !== last) { say(o); if (o.art) delete o.art; last = JSON.stringify(o); }
        $.NSRunLoop.currentRunLoop.runUntilDate($.NSDate.dateWithTimeIntervalSinceNow(1));
      }
    }
    """

    func start() { wanted = true; quickFailures = 0; launch() }
    func stop() {
        wanted = false
        (process?.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
        process?.terminationHandler = nil
        if process?.isRunning == true { process?.terminate() }
        process = nil; buffer = Data()
    }

    private func launch() {
        guard wanted, process == nil, !Settings.isTesting else { return }
        let p = Process(), out = Pipe(), started = Date()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-l", "JavaScript", "-e", Self.script]
        p.standardOutput = out; p.standardError = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.receive(d) } }
        }
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.ended(after: Date().timeIntervalSince(started)) } }
        }
        do { try p.run(); process = p } catch { onUnavailable?() }
    }
    private func ended(after s: TimeInterval) {
        process = nil; buffer = Data()
        guard wanted else { return }
        quickFailures = s < 10 ? quickFailures + 1 : 0
        guard quickFailures < 3 else { onUnavailable?(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.launch() }
    }
    private func receive(_ d: Data) {
        buffer.append(d)
        while let i = buffer.firstIndex(of: 10) {
            let line = String(decoding: buffer[buffer.startIndex..<i], as: UTF8.self)
            buffer = Data(buffer[buffer.index(after: i)...])
            if line.contains("\"error\"") && line.count < 60 { quickFailures = 3; onUnavailable?() } else if wanted { onLine?(line) }
        }
        if buffer.count > 12_000_000 { buffer = Data() }
    }

    /// One-shot commands for players without AppleScript when media keys cannot be posted.
    static func remote(_ call: String) async -> Bool {
        let s = """
        ObjC.import('Foundation');
        $.NSBundle.bundleWithPath('/System/Library/PrivateFrameworks/MediaRemote.framework/').load;
        ObjC.bindFunction('MRMediaRemoteSendCommand', ['bool', ['int', 'id']]);
        ObjC.bindFunction('MRMediaRemoteSetElapsedTime', ['void', ['double']]);
        \(call);
        $.NSRunLoop.currentRunLoop.runUntilDate($.NSDate.dateWithTimeIntervalSinceNow(0.2));
        """
        guard !Settings.isTesting else { return false }
        return await Shell.run("/usr/bin/osascript", ["-l", "JavaScript", "-e", s], timeout: 5).ok
    }
}
