import AppKit
import CoreAudio
import Darwin
import Foundation

// MARK: - Config & Credentials

struct Config: Codable {
    var requireDiscordMicActive: Bool
    var releaseDelayMs: Int
    var discordBundlePrefixes: [String]
    var triggerBundlePrefixes: [String]
    var triggerProcessNames: [String]?

    static let defaultConfig = Config(
        requireDiscordMicActive: true,
        releaseDelayMs: 250,
        discordBundlePrefixes: ["com.hnc.Discord"],
        triggerBundlePrefixes: [
            "com.electron.wispr-flow",
            "com.openai.",
            "com.anthropic.claudefordesktop",
            "com.t3tools.t3code",
            "com.google.antigravity",
            "com.apple.SpeechRecognitionCore",
            "com.apple.DictationIM",
            "com.apple.assistantd",
        ],
        triggerProcessNames: []
    )
}

struct RPCCredentials: Codable {
    let client_id: String
    let client_secret: String
    let redirect_uri: String?
}

struct RPCTokens: Codable {
    var access_token: String
    var refresh_token: String
    var expires_at: Int
    var scope: String?
}

let configDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".config/discord-auto-mute")
let configURL = configDir.appendingPathComponent("config.json")
let credsURL = configDir.appendingPathComponent("rpc-credentials.json")
let tokensURL = configDir.appendingPathComponent("rpc-tokens.json")

// MARK: - Rotating Logger

final class Logger {
    private let lock = NSLock()
    private let maxBytes: UInt64 = 512 * 1024
    private let logFilePath: String?
    private var lastWarnTimes: [String: Date] = [:]
    private let iso = ISO8601DateFormatter()

    init(logFilePath: String?) {
        self.logFilePath = logFilePath
        self.iso.formatOptions = [.withInternetDateTime]
    }

    func log(_ msg: String) {
        lock.lock()
        defer { lock.unlock() }
        writeLine("[\(iso.string(from: Date()))] \(msg)\n")
    }

    func warnRateLimited(key: String, cooldown: TimeInterval = 30.0, _ msg: String) {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        if let prev = lastWarnTimes[key], now.timeIntervalSince(prev) < cooldown {
            return
        }
        lastWarnTimes[key] = now
        writeLine("[\(iso.string(from: now))] WARN: \(msg)\n")
    }

    private func writeLine(_ line: String) {
        guard let path = logFilePath else {
            fputs(line, stdout)
            fflush(stdout)
            return
        }
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: path),
           let size = attrs[.size] as? UInt64,
           size >= maxBytes
        {
            let backup = path + ".1"
            try? fm.removeItem(atPath: backup)
            try? fm.moveItem(atPath: path, toPath: backup)
        }
        if !fm.fileExists(atPath: path) {
            let dir = (path as NSString).deletingLastPathComponent
            try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            fm.createFile(atPath: path, contents: nil)
        }
        if let fh = FileHandle(forWritingAtPath: path), let data = line.data(using: .utf8) {
            fh.seekToEndOfFile()
            fh.write(data)
            try? fh.close()
        }
    }
}

var logger = Logger(logFilePath: nil)

func loadConfig(previous: Config? = nil) -> Config {
    do {
        let data = try Data(contentsOf: configURL)
        return try JSONDecoder().decode(Config.self, from: data)
    } catch {
        if let prev = previous {
            logger.warnRateLimited(key: "config-reload", "malformed config (\(error)); keeping previous")
            return prev
        }
        return Config.defaultConfig
    }
}

func loadCredentials() -> RPCCredentials? {
    guard let data = try? Data(contentsOf: credsURL) else { return nil }
    return try? JSONDecoder().decode(RPCCredentials.self, from: data)
}

func loadTokens() -> RPCTokens? {
    guard let data = try? Data(contentsOf: tokensURL) else { return nil }
    return try? JSONDecoder().decode(RPCTokens.self, from: data)
}

func saveTokens(_ tokens: RPCTokens) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .prettyPrinted
    guard let data = try? encoder.encode(tokens) else { return }
    try? FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
    let tmpURL = tokensURL.appendingPathExtension("tmp")
    if FileManager.default.createFile(atPath: tmpURL.path, contents: data, attributes: [.posixPermissions: 0o600]) {
        _ = try? FileManager.default.replaceItemAt(tokensURL, withItemAt: tmpURL)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokensURL.path)
    }
}

func refreshOAuthToken(creds: RPCCredentials, refreshToken: String) -> RPCTokens? {
    guard let url = URL(string: "https://discord.com/api/oauth2/token") else { return nil }
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    req.setValue("DiscordAutoMute/2.0", forHTTPHeaderField: "User-Agent")

    var comps = URLComponents()
    comps.queryItems = [
        URLQueryItem(name: "client_id", value: creds.client_id),
        URLQueryItem(name: "client_secret", value: creds.client_secret),
        URLQueryItem(name: "grant_type", value: "refresh_token"),
        URLQueryItem(name: "refresh_token", value: refreshToken),
    ]
    req.httpBody = comps.percentEncodedQuery?.data(using: .utf8)

    let sem = DispatchSemaphore(value: 0)
    var result: RPCTokens?
    let task = URLSession.shared.dataTask(with: req) { data, resp, err in
        defer { sem.signal() }
        guard err == nil,
              let http = resp as? HTTPURLResponse,
              http.statusCode == 200,
              let data,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let at = obj["access_token"] as? String,
              let rt = obj["refresh_token"] as? String
        else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            logger.warnRateLimited(key: "oauth-refresh", "OAuth token refresh failed (HTTP \(code))")
            return
        }
        let expiresIn = (obj["expires_in"] as? Int) ?? 604800
        let scope = obj["scope"] as? String
        let updated = RPCTokens(
            access_token: at,
            refresh_token: rt,
            expires_at: Int(Date().timeIntervalSince1970) + expiresIn,
            scope: scope
        )
        saveTokens(updated)
        result = updated
    }
    task.resume()
    _ = sem.wait(timeout: .now() + 15.0)
    return result
}

// MARK: - Discord Local IPC Client

final class DiscordRPCClient {
    private let ioLock = NSLock()
    private var fd: Int32 = -1
    private var running = false
    private var readerThread: Thread?
    private var reconnectWork: DispatchWorkItem?
    private let stateQueue: DispatchQueue

    private(set) var isAuthenticated = false
    private(set) var liveMute: Bool?
    private(set) var liveDeaf: Bool?
    private var pendingCallbacks: [String: ([String: Any]) -> Void] = [:]

    var onVoiceSettingsUpdate: ((_ mute: Bool, _ deaf: Bool) -> Void)?
    var onDisconnect: (() -> Void)?

    init(stateQueue: DispatchQueue) {
        self.stateQueue = stateQueue
    }

    func start() {
        running = true
        connectLoop(attempt: 0)
    }

    func stop() {
        running = false
        reconnectWork?.cancel()
        reconnectWork = nil
        closeSocket()
    }

    private func closeSocket() {
        ioLock.lock()
        let cur = fd
        fd = -1
        let cbs = pendingCallbacks
        pendingCallbacks.removeAll()
        ioLock.unlock()

        if cur >= 0 {
            Darwin.shutdown(cur, SHUT_RDWR)
            Darwin.close(cur)
        }
        for (_, cb) in cbs {
            cb(["evt": "ERROR", "data": ["message": "disconnected"]])
        }
    }

    private func openIPCSocket() -> (Int32, String)? {
        let tmpdir = ProcessInfo.processInfo.environment["TMPDIR"] ?? "/tmp"
        for i in 0..<10 {
            let path = (tmpdir as NSString).appendingPathComponent("discord-ipc-\(i)")
            guard FileManager.default.fileExists(atPath: path) else { continue }
            let s = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard s >= 0 else { continue }

            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8)
            let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
            guard bytes.count <= maxLen else {
                Darwin.close(s)
                continue
            }
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: UInt8.self, capacity: maxLen + 1) { dst in
                    for (idx, b) in bytes.enumerated() { dst[idx] = b }
                    dst[bytes.count] = 0
                }
            }
            let addrLen = socklen_t(MemoryLayout<sa_family_t>.size + bytes.count + 1)
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(s, $0, addrLen)
                }
            }
            if rc == 0 {
                var one: Int32 = 1
                setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                return (s, "discord-ipc-\(i)")
            }
            Darwin.close(s)
        }
        return nil
    }

    private func writeAll(_ sock: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var sent = 0
            while sent < data.count {
                let n = Darwin.write(sock, base.advanced(by: sent), data.count - sent)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }

    private func readExact(_ sock: Int32, _ count: Int) -> Data? {
        var buf = Data(count: count)
        let ok = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var got = 0
            while got < count {
                let n = Darwin.read(sock, base.advanced(by: got), count - got)
                if n <= 0 { return false }
                got += n
            }
            return true
        }
        return ok ? buf : nil
    }

    private func sendFrame(op: UInt32, json: [String: Any]) -> Bool {
        guard let body = try? JSONSerialization.data(withJSONObject: json) else { return false }
        var hdr = Data(capacity: 8)
        var opLE = op.littleEndian
        var lenLE = UInt32(body.count).littleEndian
        withUnsafeBytes(of: &opLE) { hdr.append(contentsOf: $0) }
        withUnsafeBytes(of: &lenLE) { hdr.append(contentsOf: $0) }
        var packet = hdr
        packet.append(body)

        ioLock.lock()
        let sock = fd
        let ok = (sock >= 0) ? writeAll(sock, packet) : false
        ioLock.unlock()
        return ok
    }

    private func sendCommand(_ cmd: String, args: [String: Any] = [:], evt: String? = nil, completion: (([String: Any]) -> Void)? = nil) {
        let nonce = UUID().uuidString
        var payload: [String: Any] = ["cmd": cmd, "args": args, "nonce": nonce]
        if let evt { payload["evt"] = evt }

        if let completion {
            ioLock.lock()
            pendingCallbacks[nonce] = completion
            ioLock.unlock()
        }
        if !sendFrame(op: 1, json: payload), let completion {
            ioLock.lock()
            pendingCallbacks.removeValue(forKey: nonce)
            ioLock.unlock()
            completion(["evt": "ERROR", "data": ["message": "write failed"]])
        }
    }

    func setMute(_ mute: Bool, completion: ((Bool, Double) -> Void)? = nil) {
        let start = CFAbsoluteTimeGetCurrent()
        sendCommand("SET_VOICE_SETTINGS", args: ["mute": mute]) { [weak self] msg in
            let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            let isErr = (msg["evt"] as? String) == "ERROR"
            if !isErr, let data = msg["data"] as? [String: Any], let m = data["mute"] as? Bool {
                self?.stateQueue.async {
                    self?.liveMute = m
                    completion?(m == mute, ms)
                }
            } else {
                self?.stateQueue.async {
                    completion?(false, ms)
                }
            }
        }
    }

    func setMuteSync(_ mute: Bool, timeoutSeconds: Double = 2.0) -> (ok: Bool, ms: Double) {
        let sem = DispatchSemaphore(value: 0)
        var result: (Bool, Double) = (false, 0)
        let start = CFAbsoluteTimeGetCurrent()
        sendCommand("SET_VOICE_SETTINGS", args: ["mute": mute]) { msg in
            let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            let isErr = (msg["evt"] as? String) == "ERROR"
            if !isErr, let data = msg["data"] as? [String: Any], let m = data["mute"] as? Bool {
                result = (m == mute, ms)
            } else {
                result = (false, ms)
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + timeoutSeconds)
        return result
    }

    private func scheduleReconnect(attempt: Int) {
        guard running else { return }
        let delay = min(5.0, max(1.0, pow(1.5, Double(min(attempt, 6)))))
        let work = DispatchWorkItem { [weak self] in
            self?.connectLoop(attempt: attempt + 1)
        }
        reconnectWork = work
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: work)
    }

    func forceReconnect() {
        closeSocket()
    }

    private func connectLoop(attempt: Int) {
        guard running else { return }
        guard let creds = loadCredentials(), var tokens = loadTokens() else {
            logger.warnRateLimited(key: "rpc-no-creds", "Missing rpc-credentials.json or rpc-tokens.json; waiting...")
            scheduleReconnect(attempt: attempt)
            return
        }

        // Proactively refresh if token expires within 1 hour.
        let now = Int(Date().timeIntervalSince1970)
        if tokens.expires_at - now < 3600 {
            if let refreshed = refreshOAuthToken(creds: creds, refreshToken: tokens.refresh_token) {
                tokens = refreshed
                logger.log("Refreshed Discord OAuth2 token")
            }
        }

        guard let (sock, name) = openIPCSocket() else {
            logger.warnRateLimited(key: "rpc-no-sock", "Discord IPC socket unavailable (Discord not running?); retrying...")
            scheduleReconnect(attempt: attempt)
            return
        }

        ioLock.lock()
        fd = sock
        ioLock.unlock()

        // Send handshake (op=0)
        guard sendFrame(op: 0, json: ["v": 1, "client_id": creds.client_id]) else {
            closeSocket()
            scheduleReconnect(attempt: attempt)
            return
        }

        // Wait for READY frame
        guard let ready = readOneFrame(sock),
              (ready.json["evt"] as? String) == "READY"
        else {
            logger.warnRateLimited(key: "rpc-handshake", "Discord RPC handshake failed; retrying...")
            closeSocket()
            scheduleReconnect(attempt: attempt)
            return
        }

        // Start background reader thread
        let thread = Thread { [weak self] in
            self?.readLoop(sock: sock)
        }
        thread.name = "DiscordRPCReader"
        readerThread = thread
        thread.start()

        // Authenticate
        authenticate(creds: creds, tokens: tokens, sockName: name, allowRefresh: true)
    }

    private func authenticate(creds: RPCCredentials, tokens: RPCTokens, sockName: String, allowRefresh: Bool) {
        sendCommand("AUTHENTICATE", args: ["access_token": tokens.access_token]) { [weak self] msg in
            guard let self else { return }
            if (msg["evt"] as? String) == "ERROR" {
                if allowRefresh, let refreshed = refreshOAuthToken(creds: creds, refreshToken: tokens.refresh_token) {
                    logger.log("Refreshed expired Discord token; retrying AUTHENTICATE")
                    self.authenticate(creds: creds, tokens: refreshed, sockName: sockName, allowRefresh: false)
                    return
                }
                logger.warnRateLimited(key: "rpc-auth-err", "Discord RPC AUTHENTICATE failed: \(msg["data"] ?? "")")
                self.closeSocket()
                return
            }

            // Authenticated! Fetch initial voice settings and subscribe to live updates.
            self.sendCommand("GET_VOICE_SETTINGS") { [weak self] vsMsg in
                guard let self else { return }
                let data = vsMsg["data"] as? [String: Any]
                let mute = data?["mute"] as? Bool
                let deaf = data?["deaf"] as? Bool
                self.stateQueue.async {
                    self.isAuthenticated = true
                    self.liveMute = mute
                    self.liveDeaf = deaf
                    logger.log("Discord RPC connected (\(sockName)); mute=\(mute.map(String.init) ?? "nil") deaf=\(deaf.map(String.init) ?? "nil")")
                }
                self.sendCommand("SUBSCRIBE", evt: "VOICE_SETTINGS_UPDATE")
            }
        }
    }

    private func readOneFrame(_ sock: Int32) -> (op: UInt32, json: [String: Any])? {
        guard let hdr = readExact(sock, 8) else { return nil }
        let op = hdr.withUnsafeBytes { $0.load(fromByteOffset: 0, as: UInt32.self).littleEndian }
        let len = hdr.withUnsafeBytes { $0.load(fromByteOffset: 4, as: UInt32.self).littleEndian }
        guard len < 10_000_000, let body = readExact(sock, Int(len)) else { return nil }
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        return (op, obj)
    }

    private func readLoop(sock: Int32) {
        while running {
            guard let frame = readOneFrame(sock) else { break }
            if frame.op == 3 {
                _ = sendFrame(op: 4, json: frame.json)
                continue
            }
            if frame.op == 2 {
                break
            }
            if let nonce = frame.json["nonce"] as? String {
                ioLock.lock()
                let cb = pendingCallbacks.removeValue(forKey: nonce)
                ioLock.unlock()
                if let cb {
                    cb(frame.json)
                    continue
                }
            }
            if (frame.json["cmd"] as? String) == "DISPATCH",
               (frame.json["evt"] as? String) == "VOICE_SETTINGS_UPDATE",
               let data = frame.json["data"] as? [String: Any],
               let mute = data["mute"] as? Bool
            {
                let deaf = (data["deaf"] as? Bool) ?? false
                stateQueue.async { [weak self] in
                    self?.liveMute = mute
                    self?.liveDeaf = deaf
                    self?.onVoiceSettingsUpdate?(mute, deaf)
                }
            }
        }

        closeSocket()
        stateQueue.async { [weak self] in
            guard let self else { return }
            let wasAuth = self.isAuthenticated
            self.isAuthenticated = false
            self.liveMute = nil
            self.liveDeaf = nil
            if wasAuth {
                logger.log("Discord RPC disconnected; will auto-reconnect")
            }
            self.onDisconnect?()
        }
        if running {
            scheduleReconnect(attempt: 0)
        }
    }
}

// MARK: - CoreAudio Process Mic Detection

func processName(for pid: pid_t) -> String {
    var buf = [CChar](repeating: 0, count: 4096)
    let len = proc_name(pid, &buf, UInt32(buf.count))
    return len > 0 ? String(cString: buf) : ""
}

struct AudioProcInfo {
    let objectID: AudioObjectID
    let pid: pid_t
    let bundleID: String
    let name: String
    let isRunningInput: Bool?
}

func readProcessObjectIDs() -> [AudioObjectID]? {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyProcessObjectList,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else {
        return nil
    }
    if size == 0 { return [] }
    let count = Int(size) / MemoryLayout<AudioObjectID>.size
    var objs = [AudioObjectID](repeating: 0, count: count)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &objs) == noErr else {
        return nil
    }
    return objs
}

func readAudioProcInfo(_ obj: AudioObjectID) -> AudioProcInfo? {
    var pid: pid_t = 0
    var pidSize = UInt32(MemoryLayout<pid_t>.size)
    var aPid = AudioObjectPropertyAddress(
        mSelector: kAudioProcessPropertyPID,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    guard AudioObjectGetPropertyData(obj, &aPid, 0, nil, &pidSize, &pid) == noErr, pid > 0 else {
        return nil
    }

    var runIn: UInt32 = 0
    var runSize = UInt32(MemoryLayout<UInt32>.size)
    var aIn = AudioObjectPropertyAddress(
        mSelector: kAudioProcessPropertyIsRunningInput,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    let inErr = AudioObjectGetPropertyData(obj, &aIn, 0, nil, &runSize, &runIn)
    let isRunningInput: Bool? = (inErr == noErr) ? (runIn != 0) : nil

    var bid: Unmanaged<CFString>? = nil
    var bidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    var aBid = AudioObjectPropertyAddress(
        mSelector: kAudioProcessPropertyBundleID,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    _ = AudioObjectGetPropertyData(obj, &aBid, 0, nil, &bidSize, &bid)
    let bundle = (bid?.takeRetainedValue() as String?) ?? ""

    return AudioProcInfo(
        objectID: obj,
        pid: pid,
        bundleID: bundle,
        name: processName(for: pid),
        isRunningInput: isRunningInput
    )
}

// MARK: - Daemon Controller

final class AutoMuteController {
    private let queue = DispatchQueue(label: "local.discord.automute.queue")
    private let watchOnly: Bool
    private let rpc: DiscordRPCClient
    private var config: Config
    private var lastConfigMtime: Date?
    private var listeners: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]
    private var listListener: AudioObjectPropertyListenerBlock?
    private var wakeObserver: NSObjectProtocol?

    private var ownedMute = false
    private var rpcInFlight = false
    private var pendingRelease: DispatchWorkItem?
    private var activeCallTimer: DispatchSourceTimer?
    private var lastActiveSummary = ""

    init(watchOnly: Bool) {
        self.watchOnly = watchOnly
        self.rpc = DiscordRPCClient(stateQueue: queue)
        self.config = loadConfig()
        self.lastConfigMtime = Self.configMtime()
    }

    private static func configMtime() -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: configURL.path)[.modificationDate]) as? Date
    }

    private func reloadConfigIfChanged() {
        let mtime = Self.configMtime()
        if mtime != lastConfigMtime {
            lastConfigMtime = mtime
            config = loadConfig(previous: config)
            logger.log("Reloaded config (mode=rpc, triggers=\(config.triggerBundlePrefixes.count))")
        }
    }

    func start() {
        if !watchOnly {
            rpc.onVoiceSettingsUpdate = { [weak self] mute, _ in
                guard let self else { return }
                // If user manually unmuted in Discord while we owned mute, drop ownership so we stay in sync.
                if self.ownedMute && !self.rpcInFlight && !mute {
                    self.ownedMute = false
                    self.pendingRelease?.cancel()
                    self.pendingRelease = nil
                    logger.log("User manually unmuted Discord; cleared mute ownership")
                }
            }
            rpc.onDisconnect = { [weak self] in
                guard let self else { return }
                self.ownedMute = false
                self.rpcInFlight = false
                self.pendingRelease?.cancel()
                self.pendingRelease = nil
            }
            rpc.start()
            logger.log("Started DiscordAutoMute (mode=Local RPC, zero Accessibility needed)")
        } else {
            logger.log("Watch mode: logging CoreAudio mic input transitions (no RPC actions)")
        }

        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.queue.async {
                self?.syncListenersAndEvaluate()
            }
        }
        listListener = block
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, queue, block)

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.queue.async {
                logger.log("System woke from sleep; resyncing CoreAudio listeners")
                self?.syncListenersAndEvaluate()
            }
        }

        queue.async {
            self.syncListenersAndEvaluate()
        }
    }

    func shutdown() {
        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            wakeObserver = nil
        }
        queue.sync {
            activeCallTimer?.cancel()
            activeCallTimer = nil
            pendingRelease?.cancel()
            pendingRelease = nil
            if ownedMute && rpc.isAuthenticated && rpc.liveMute == true {
                let res = rpc.setMuteSync(false, timeoutSeconds: 1.5)
                if res.ok {
                    logger.log(String(format: "MUTE OFF (shutdown cleanup, %.1f ms)", res.ms))
                }
            }
            ownedMute = false
            rpc.stop()
        }
    }

    private func setActiveCallTimer(enabled: Bool) {
        if enabled {
            guard activeCallTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(200), repeating: .milliseconds(200))
            timer.setEventHandler { [weak self] in
                self?.evaluateState()
            }
            timer.resume()
            activeCallTimer = timer
        } else {
            activeCallTimer?.cancel()
            activeCallTimer = nil
        }
    }

    private func syncListenersAndEvaluate() {
        guard let ids = readProcessObjectIDs() else {
            logger.warnRateLimited(key: "ca-list", "CoreAudio process list read failed; holding current state")
            return
        }
        let currentIDs = Set(ids)
        let existingIDs = Set(listeners.keys)

        for oldID in existingIDs.subtracting(currentIDs) {
            if let block = listeners.removeValue(forKey: oldID) {
                var addr = AudioObjectPropertyAddress(
                    mSelector: kAudioProcessPropertyIsRunningInput,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                AudioObjectRemovePropertyListenerBlock(oldID, &addr, queue, block)
            }
        }

        for newID in currentIDs.subtracting(existingIDs) {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningInput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.evaluateState()
            }
            if AudioObjectAddPropertyListenerBlock(newID, &addr, queue, block) == noErr {
                listeners[newID] = block
            }
        }

        evaluateState()
    }

    private func matchesDiscord(_ info: AudioProcInfo) -> Bool {
        config.discordBundlePrefixes.contains { !info.bundleID.isEmpty && info.bundleID.hasPrefix($0) }
    }

    private func matchesTrigger(_ info: AudioProcInfo) -> Bool {
        if matchesDiscord(info) { return false }
        if !info.bundleID.isEmpty,
           config.triggerBundlePrefixes.contains(where: { info.bundleID.hasPrefix($0) })
        {
            return true
        }
        if let names = config.triggerProcessNames,
           !info.name.isEmpty,
           names.contains(where: { info.name.localizedCaseInsensitiveContains($0) })
        {
            return true
        }
        return false
    }

    private func evaluateState() {
        reloadConfigIfChanged()

        guard let ids = readProcessObjectIDs() else {
            logger.warnRateLimited(key: "ca-read", "CoreAudio read failed; holding mute state")
            return
        }
        let infos = ids.compactMap(readAudioProcInfo)
        var reliable = true
        var activeInputs: [AudioProcInfo] = []
        for info in infos {
            if let running = info.isRunningInput {
                if running { activeInputs.append(info) }
            } else if matchesDiscord(info) || matchesTrigger(info) {
                reliable = false
            }
        }

        if watchOnly {
            let summary = activeInputs
                .map { "\($0.bundleID.isEmpty ? $0.name : $0.bundleID)(pid=\($0.pid))" }
                .sorted()
                .joined(separator: ", ")
            if summary != lastActiveSummary {
                lastActiveSummary = summary
                logger.log("MIC ACTIVE: \(summary.isEmpty ? "(none)" : summary)")
            }
            return
        }

        let discordActive = activeInputs.contains(where: matchesDiscord)
        let activeTriggers = activeInputs.filter(matchesTrigger)
        let triggerActive = !activeTriggers.isEmpty

        setActiveCallTimer(enabled: discordActive || ownedMute)

        if !reliable {
            logger.warnRateLimited(key: "ca-unreliable", "CoreAudio input property read failed; holding state")
            return
        }

        let shouldHoldMute = triggerActive && (ownedMute || !config.requireDiscordMicActive || discordActive)

        if shouldHoldMute {
            pendingRelease?.cancel()
            pendingRelease = nil

            guard !ownedMute && !rpcInFlight else { return }
            guard rpc.isAuthenticated, let currentMute = rpc.liveMute else {
                logger.warnRateLimited(key: "rpc-unready", "trigger active but Discord RPC not authenticated yet")
                return
            }
            if currentMute {
                // Already manually muted in Discord; leave muted and do NOT take ownership.
                return
            }

            let names = activeTriggers.map { $0.bundleID.isEmpty ? $0.name : $0.bundleID }.joined(separator: ", ")
            rpcInFlight = true
            rpc.setMute(true) { [weak self] ok, ms in
                guard let self else { return }
                self.rpcInFlight = false
                if ok {
                    self.ownedMute = true
                    logger.log(String(format: "MUTE ON (RPC, %.1f ms) <- %@", ms, names))
                    // Re-evaluate in case trigger ended while RPC call was in flight.
                    self.evaluateState()
                } else {
                    logger.warnRateLimited(key: "rpc-mute-fail", "Discord RPC SET_VOICE_SETTINGS(mute: true) failed")
                }
            }
        } else if ownedMute && !rpcInFlight {
            if pendingRelease == nil {
                let delay = max(0, config.releaseDelayMs)
                let item = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.pendingRelease = nil
                    guard self.ownedMute && !self.rpcInFlight else { return }

                    // Re-check CoreAudio fresh before unmuting.
                    guard let freshIds = readProcessObjectIDs() else { return }
                    let freshInfos = freshIds.compactMap(readAudioProcInfo)
                    for info in freshInfos {
                        if self.matchesTrigger(info) {
                            if info.isRunningInput == nil || info.isRunningInput == true {
                                return
                            }
                        }
                    }

                    guard self.rpc.isAuthenticated else {
                        self.ownedMute = false
                        return
                    }
                    if self.rpc.liveMute == false {
                        self.ownedMute = false
                        logger.log("MUTE OFF (already unmuted)")
                        return
                    }

                    self.rpcInFlight = true
                    self.rpc.setMute(false) { [weak self] ok, ms in
                        guard let self else { return }
                        self.rpcInFlight = false
                        if ok {
                            self.ownedMute = false
                            logger.log(String(format: "MUTE OFF (RPC, %.1f ms)", ms))
                        } else {
                            logger.warnRateLimited(key: "rpc-unmute-fail", "Discord RPC SET_VOICE_SETTINGS(mute: false) failed; retrying")
                        }
                    }
                }
                pendingRelease = item
                queue.asyncAfter(deadline: .now() + .milliseconds(delay), execute: item)
            }
        }
    }
}

// MARK: - CLI Entrypoint

let args = Array(CommandLine.arguments.dropFirst())

if let idx = args.firstIndex(of: "--log-file"), idx + 1 < args.count {
    logger = Logger(logFilePath: args[idx + 1])
}

if args.contains("--help") || args.contains("-h") {
    print("""
    DiscordAutoMute - auto-mute Discord via Local RPC while transcription apps use the mic.

    USAGE:
      DiscordAutoMute [--log-file <path>]  Run daemon (reads ~/.config/discord-auto-mute/config.json)
      DiscordAutoMute --watch              Log live CoreAudio mic-active apps without acting
      DiscordAutoMute --status             Check Discord RPC connection, mute state, and active mics
      DiscordAutoMute --test-mute [secs]   Safe RPC mute + restore test (refuses if already muted)
    """)
    exit(0)
}

if args.contains("--status") || args.contains("--test-mute") {
    let q = DispatchQueue(label: "cli.rpc")
    let rpc = DiscordRPCClient(stateQueue: q)
    rpc.start()

    var authed = false
    for _ in 0..<50 {
        var ready = false
        q.sync { ready = rpc.isAuthenticated && rpc.liveMute != nil }
        if ready {
            authed = true
            break
        }
        Thread.sleep(forTimeInterval: 0.1)
    }
    guard authed else {
        logger.log("ERROR: Could not authenticate with Discord Local RPC within 5s")
        rpc.stop()
        exit(1)
    }

    var initMute = false
    var initDeaf = false
    q.sync {
        initMute = rpc.liveMute ?? false
        initDeaf = rpc.liveDeaf ?? false
    }

    if args.contains("--status") {
        let active = (readProcessObjectIDs() ?? [])
            .compactMap(readAudioProcInfo)
            .filter { $0.isRunningInput == true }
            .map { "\($0.bundleID.isEmpty ? $0.name : $0.bundleID)(pid=\($0.pid))" }
            .joined(separator: ", ")
        logger.log("STATUS: rpc=connected mute=\(initMute) deaf=\(initDeaf) activeMics=[\(active)]")
        rpc.stop()
        exit(0)
    }

    // --test-mute
    let secs: Double
    if let idx = args.firstIndex(of: "--test-mute"), idx + 1 < args.count, let v = Double(args[idx + 1]) {
        secs = v
    } else {
        secs = 2.0
    }
    guard !initMute else {
        logger.log("TEST-MUTE: refusing because Discord is already muted (mute=true)")
        rpc.stop()
        exit(4)
    }
    let r1 = rpc.setMuteSync(true)
    guard r1.ok else {
        logger.log("TEST-MUTE: FAIL mute failed")
        rpc.stop()
        exit(2)
    }
    logger.log(String(format: "TEST-MUTE: muted in %.1f ms; holding %.1fs...", r1.ms, secs))
    Thread.sleep(forTimeInterval: max(0.5, secs))
    let r2 = rpc.setMuteSync(false)
    guard r2.ok else {
        logger.log("TEST-MUTE: FAIL unmute failed")
        rpc.stop()
        exit(3)
    }
    logger.log(String(format: "TEST-MUTE: PASS restored unmuted in %.1f ms", r2.ms))
    rpc.stop()
    exit(0)
}

let watchOnly = args.contains("--watch")
let controller = AutoMuteController(watchOnly: watchOnly)

signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)

let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sigInt.setEventHandler {
    controller.shutdown()
    exit(0)
}
sigInt.resume()

let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
sigTerm.setEventHandler {
    controller.shutdown()
    exit(0)
}
sigTerm.resume()

controller.start()
RunLoop.main.run()
