import AppKit
import CoreAudio
import Darwin
import Foundation

// MARK: - Config & Credentials

struct Config: Codable {
    var showMenuBarIcon: Bool?
    var showMenuBarOnlyInCall: Bool?
    var requireDiscordMicActive: Bool
    var releaseDelayMs: Int
    var discordBundlePrefixes: [String]
    var triggerBundlePrefixes: [String]
    var triggerProcessNames: [String]?

    var menuBarEnabled: Bool { showMenuBarIcon ?? true }
    var menuBarOnlyInCall: Bool { showMenuBarOnlyInCall ?? true }

    static let defaultConfig = Config(
        showMenuBarIcon: true,
        showMenuBarOnlyInCall: true,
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
    private(set) var inVoiceChannel = false
    private var pendingCallbacks: [String: ([String: Any]) -> Void] = [:]

    var onConnect: ((_ mute: Bool?, _ deaf: Bool?, _ inCall: Bool) -> Void)?
    var onVoiceSettingsUpdate: ((_ mute: Bool, _ deaf: Bool) -> Void)?
    var onVoiceChannelChange: ((_ inCall: Bool) -> Void)?
    var onDisconnect: (() -> Void)?

    init(stateQueue: DispatchQueue) {
        self.stateQueue = stateQueue
    }

    func start() {
        running = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.connectLoop(attempt: 0)
        }
    }

    func stop() {
        running = false
        reconnectWork?.cancel()
        reconnectWork = nil
        closeSocket()
    }

    func forceReconnect() {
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

    private func setRecvTimeout(_ sock: Int32, seconds: Int) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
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

    private func sendCommand(
        _ cmd: String,
        args: [String: Any] = [:],
        evt: String? = nil,
        timeoutSeconds: Double = 2.0,
        completion: (([String: Any]) -> Void)? = nil
    ) {
        let nonce = UUID().uuidString
        var payload: [String: Any] = ["cmd": cmd, "args": args, "nonce": nonce]
        if let evt { payload["evt"] = evt }

        if let completion {
            ioLock.lock()
            pendingCallbacks[nonce] = completion
            ioLock.unlock()

            // Guarantee every RPC command completes within timeoutSeconds so callers never wedge.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                guard let self else { return }
                self.ioLock.lock()
                let timedOut = self.pendingCallbacks.removeValue(forKey: nonce)
                self.ioLock.unlock()
                if let cb = timedOut {
                    logger.warnRateLimited(key: "rpc-timeout-\(cmd)", "Discord RPC \(cmd) timed out after \(timeoutSeconds)s; reconnecting")
                    cb(["evt": "ERROR", "data": ["message": "timeout"]])
                    self.closeSocket()
                }
            }
        }
        if !sendFrame(op: 1, json: payload), completion != nil {
            ioLock.lock()
            let cb = pendingCallbacks.removeValue(forKey: nonce)
            ioLock.unlock()
            cb?(["evt": "ERROR", "data": ["message": "write failed"]])
        }
    }

    func fetchMuteState(completion: @escaping (Bool?) -> Void) {
        sendCommand("GET_VOICE_SETTINGS", timeoutSeconds: 2.0) { [weak self] msg in
            let isErr = (msg["evt"] as? String) == "ERROR"
            if !isErr, let data = msg["data"] as? [String: Any], let m = data["mute"] as? Bool {
                let d = data["deaf"] as? Bool
                self?.stateQueue.async {
                    self?.liveMute = m
                    if let d { self?.liveDeaf = d }
                    completion(m)
                }
            } else {
                self?.stateQueue.async {
                    completion(nil)
                }
            }
        }
    }

    func setMute(_ mute: Bool, completion: ((Bool, Double) -> Void)? = nil) {
        let start = CFAbsoluteTimeGetCurrent()
        sendCommand("SET_VOICE_SETTINGS", args: ["mute": mute], timeoutSeconds: 2.0) { [weak self] msg in
            let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            let isErr = (msg["evt"] as? String) == "ERROR"
            if !isErr, let data = msg["data"] as? [String: Any], let m = data["mute"] as? Bool {
                let d = data["deaf"] as? Bool
                self?.stateQueue.async {
                    self?.liveMute = m
                    if let d { self?.liveDeaf = d }
                    completion?(m == mute, ms)
                }
            } else {
                self?.stateQueue.async {
                    completion?(false, ms)
                }
            }
        }
    }

    func setDeaf(_ deaf: Bool, completion: ((Bool, Double) -> Void)? = nil) {
        let start = CFAbsoluteTimeGetCurrent()
        sendCommand("SET_VOICE_SETTINGS", args: ["deaf": deaf], timeoutSeconds: 2.0) { [weak self] msg in
            let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            let isErr = (msg["evt"] as? String) == "ERROR"
            if !isErr, let data = msg["data"] as? [String: Any], let d = data["deaf"] as? Bool {
                let m = data["mute"] as? Bool
                self?.stateQueue.async {
                    self?.liveDeaf = d
                    if let m { self?.liveMute = m }
                    completion?(d == deaf, ms)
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
        sendCommand("SET_VOICE_SETTINGS", args: ["mute": mute], timeoutSeconds: timeoutSeconds) { msg in
            let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            let isErr = (msg["evt"] as? String) == "ERROR"
            if !isErr, let data = msg["data"] as? [String: Any], let m = data["mute"] as? Bool {
                result = (m == mute, ms)
            } else {
                result = (false, ms)
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + timeoutSeconds + 0.2)
        return result
    }

    func fetchSelectedVoiceChannel(completion: ((Bool) -> Void)? = nil) {
        sendCommand("GET_SELECTED_VOICE_CHANNEL", timeoutSeconds: 2.0) { [weak self] msg in
            let isErr = (msg["evt"] as? String) == "ERROR"
            let inCall: Bool
            if !isErr,
               let data = msg["data"] as? [String: Any],
               let id = data["id"] as? String,
               !id.isEmpty
            {
                inCall = true
            } else {
                inCall = false
            }
            self?.stateQueue.async {
                self?.inVoiceChannel = inCall
                completion?(inCall)
            }
        }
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

    private func connectLoop(attempt: Int) {
        guard running else { return }
        guard let creds = loadCredentials(), var tokens = loadTokens() else {
            logger.warnRateLimited(key: "rpc-no-creds", "Missing rpc-credentials.json or rpc-tokens.json; waiting...")
            scheduleReconnect(attempt: attempt)
            return
        }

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

        // Bound handshake read with a 3s timeout, then clear timeout for steady-state reader loop.
        setRecvTimeout(sock, seconds: 3)

        ioLock.lock()
        fd = sock
        ioLock.unlock()

        guard sendFrame(op: 0, json: ["v": 1, "client_id": creds.client_id]) else {
            closeSocket()
            scheduleReconnect(attempt: attempt)
            return
        }

        guard let ready = readOneFrame(sock),
              (ready.json["evt"] as? String) == "READY"
        else {
            logger.warnRateLimited(key: "rpc-handshake", "Discord RPC handshake failed; retrying...")
            closeSocket()
            scheduleReconnect(attempt: attempt)
            return
        }

        setRecvTimeout(sock, seconds: 0)

        let thread = Thread { [weak self] in
            self?.readLoop(sock: sock)
        }
        thread.name = "DiscordRPCReader"
        readerThread = thread
        thread.start()

        authenticate(creds: creds, tokens: tokens, sockName: name, allowRefresh: true)
    }

    private func authenticate(creds: RPCCredentials, tokens: RPCTokens, sockName: String, allowRefresh: Bool) {
        sendCommand("AUTHENTICATE", args: ["access_token": tokens.access_token], timeoutSeconds: 5.0) { [weak self] msg in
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

            self.sendCommand("GET_VOICE_SETTINGS", timeoutSeconds: 3.0) { [weak self] vsMsg in
                guard let self else { return }
                let vsData = vsMsg["data"] as? [String: Any]
                let mute = vsData?["mute"] as? Bool
                let deaf = vsData?["deaf"] as? Bool

                self.sendCommand("GET_SELECTED_VOICE_CHANNEL", timeoutSeconds: 3.0) { [weak self] vcMsg in
                    guard let self else { return }
                    let vcData = vcMsg["data"] as? [String: Any]
                    let channelId = vcData?["id"] as? String
                    let inCall = (channelId != nil && !(channelId?.isEmpty ?? true))

                    self.stateQueue.async {
                        self.isAuthenticated = true
                        self.liveMute = mute
                        self.liveDeaf = deaf
                        self.inVoiceChannel = inCall
                        logger.log("Discord RPC connected (\(sockName)); inCall=\(inCall) mute=\(mute.map(String.init) ?? "nil") deaf=\(deaf.map(String.init) ?? "nil")")
                        self.onConnect?(mute, deaf, inCall)
                    }
                    self.sendCommand("SUBSCRIBE", evt: "VOICE_SETTINGS_UPDATE", timeoutSeconds: 3.0)
                    self.sendCommand("SUBSCRIBE", evt: "VOICE_CHANNEL_SELECT", timeoutSeconds: 3.0)
                }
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
               let evt = frame.json["evt"] as? String
            {
                if evt == "VOICE_SETTINGS_UPDATE",
                   let data = frame.json["data"] as? [String: Any],
                   let mute = data["mute"] as? Bool
                {
                    let deaf = (data["deaf"] as? Bool) ?? false
                    stateQueue.async { [weak self] in
                        self?.liveMute = mute
                        self?.liveDeaf = deaf
                        self?.onVoiceSettingsUpdate?(mute, deaf)
                    }
                } else if evt == "VOICE_CHANNEL_SELECT" {
                    let data = frame.json["data"] as? [String: Any]
                    let channelId = data?["channel_id"] as? String
                    let inCall = (channelId != nil && !(channelId?.isEmpty ?? true))
                    stateQueue.async { [weak self] in
                        self?.inVoiceChannel = inCall
                        self?.onVoiceChannelChange?(inCall)
                    }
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
            self.inVoiceChannel = false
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

// MARK: - CoreAudio Process Mic Detection (Cached Metadata)

func processName(for pid: pid_t) -> String {
    var buf = [CChar](repeating: 0, count: 4096)
    let len = proc_name(pid, &buf, UInt32(buf.count))
    return len > 0 ? String(cString: buf) : ""
}

struct CachedProcMeta {
    let objectID: AudioObjectID
    let pid: pid_t
    let bundleID: String
    let name: String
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

func readProcMeta(_ obj: AudioObjectID) -> CachedProcMeta? {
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

    var bid: Unmanaged<CFString>? = nil
    var bidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    var aBid = AudioObjectPropertyAddress(
        mSelector: kAudioProcessPropertyBundleID,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    _ = AudioObjectGetPropertyData(obj, &aBid, 0, nil, &bidSize, &bid)
    let bundle = (bid?.takeRetainedValue() as String?) ?? ""

    return CachedProcMeta(objectID: obj, pid: pid, bundleID: bundle, name: processName(for: pid))
}

func readIsRunningInput(_ obj: AudioObjectID) -> Bool? {
    var runIn: UInt32 = 0
    var runSize = UInt32(MemoryLayout<UInt32>.size)
    var aIn = AudioObjectPropertyAddress(
        mSelector: kAudioProcessPropertyIsRunningInput,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    let err = AudioObjectGetPropertyData(obj, &aIn, 0, nil, &runSize, &runIn)
    return (err == noErr) ? (runIn != 0) : nil
}

// MARK: - macOS Menu Bar Status Item

struct MenuBarSnapshot: Equatable {
    var visible: Bool
    var connected: Bool
    var inVoice: Bool
    var muted: Bool
    var deafened: Bool
    var autoMuted: Bool
    var paused: Bool
}

final class MenuBarController: NSObject {
    private var statusItem: NSStatusItem?
    private var lastSnapshot: MenuBarSnapshot?
    private let logFilePath: String

    private let statusMenuItem = NSMenuItem(title: "Discord: Connecting…", action: nil, keyEquivalent: "")
    private let muteMenuItem = NSMenuItem(title: "Mute Discord", action: #selector(onToggleMute), keyEquivalent: "")
    private let deafMenuItem = NSMenuItem(title: "Deafen Discord", action: #selector(onToggleDeaf), keyEquivalent: "")
    private let pauseMenuItem = NSMenuItem(title: "Pause Auto-Mute", action: #selector(onTogglePause), keyEquivalent: "")
    private let openConfigItem = NSMenuItem(title: "Open Config…", action: #selector(onOpenConfig), keyEquivalent: "")
    private let openLogsItem = NSMenuItem(title: "Open Logs…", action: #selector(onOpenLogs), keyEquivalent: "")
    private let reconnectItem = NSMenuItem(title: "Reconnect Discord RPC", action: #selector(onReconnect), keyEquivalent: "")
    private let restartItem = NSMenuItem(title: "Restart Daemon", action: #selector(onRestart), keyEquivalent: "")

    var toggleMuteHandler: (() -> Void)?
    var toggleDeafHandler: (() -> Void)?
    var togglePauseHandler: (() -> Void)?
    var reconnectHandler: (() -> Void)?
    var restartHandler: (() -> Void)?

    init(logFilePath: String) {
        self.logFilePath = logFilePath
        super.init()
        statusMenuItem.isEnabled = false
        for item in [muteMenuItem, deafMenuItem, pauseMenuItem, openConfigItem, openLogsItem, reconnectItem, restartItem] {
            item.target = self
        }
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(statusMenuItem)
        menu.addItem(.separator())
        menu.addItem(muteMenuItem)
        menu.addItem(deafMenuItem)
        menu.addItem(pauseMenuItem)
        menu.addItem(.separator())
        menu.addItem(openConfigItem)
        menu.addItem(openLogsItem)
        menu.addItem(reconnectItem)
        menu.addItem(.separator())
        menu.addItem(restartItem)
        return menu
    }

    private func makeSymbolImage(_ name: String, color: NSColor?) -> NSImage? {
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: "Discord Voice Status") else {
            return nil
        }
        if let color {
            let cfg = NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
            let img = base.withSymbolConfiguration(cfg) ?? base
            img.isTemplate = false
            return img
        } else {
            let cfg = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
            let img = base.withSymbolConfiguration(cfg) ?? base
            img.isTemplate = true
            return img
        }
    }

    func update(_ snap: MenuBarSnapshot) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.update(snap)
            }
            return
        }
        if snap == lastSnapshot { return }
        lastSnapshot = snap

        if !snap.visible {
            if let item = statusItem {
                NSStatusBar.system.removeStatusItem(item)
                statusItem = nil
            }
            return
        }

        if statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            item.menu = buildMenu()
            statusItem = item
        }

        let symbolName: String
        let tintColor: NSColor?
        let label: String

        if !snap.connected {
            symbolName = "mic.badge.xmark"
            tintColor = nil
            label = "Discord: Disconnected"
        } else if snap.deafened {
            symbolName = "speaker.slash.fill"
            tintColor = .systemRed
            label = "Discord: Deafened"
        } else if snap.autoMuted && snap.muted {
            symbolName = "mic.slash.fill"
            tintColor = .systemOrange
            label = "Discord: Auto-Muted (Dictating)"
        } else if snap.muted {
            symbolName = "mic.slash.fill"
            tintColor = .systemRed
            label = "Discord: Muted"
        } else if snap.inVoice {
            symbolName = "mic.fill"
            tintColor = .systemGreen
            label = "Discord: Unmuted (In Voice)"
        } else {
            symbolName = "mic.fill"
            tintColor = nil
            label = "Discord: Unmuted (Idle)"
        }

        if let btn = statusItem?.button {
            btn.image = makeSymbolImage(symbolName, color: tintColor)
            btn.toolTip = snap.paused ? "\(label) · Auto-Mute Paused" : label
        }

        statusMenuItem.title = snap.paused ? "\(label) · Paused" : label
        muteMenuItem.isEnabled = snap.connected
        muteMenuItem.title = snap.muted ? "Unmute Discord" : "Mute Discord"
        deafMenuItem.isEnabled = snap.connected
        deafMenuItem.title = snap.deafened ? "Undeafen Discord" : "Deafen Discord"
        pauseMenuItem.title = snap.paused ? "Resume Auto-Mute" : "Pause Auto-Mute"
    }

    @objc private func onToggleMute() { toggleMuteHandler?() }
    @objc private func onToggleDeaf() { toggleDeafHandler?() }
    @objc private func onTogglePause() { togglePauseHandler?() }
    @objc private func onReconnect() { reconnectHandler?() }
    @objc private func onRestart() { restartHandler?() }

    @objc private func onOpenConfig() {
        NSWorkspace.shared.open(configURL)
    }

    @objc private func onOpenLogs() {
        NSWorkspace.shared.open(URL(fileURLWithPath: logFilePath))
    }
}

// MARK: - Daemon Controller

final class AutoMuteController {
    private let queue = DispatchQueue(label: "local.discord.automute.queue")
    private let watchOnly: Bool
    private let rpc: DiscordRPCClient
    private let menuBar: MenuBarController?
    private var config: Config
    private var lastConfigMtime: Date?
    private var listeners: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]
    private var metaCache: [AudioObjectID: CachedProcMeta] = [:]
    private var listListener: AudioObjectPropertyListenerBlock?
    private var wakeObserver: NSObjectProtocol?

    private var ownedMute = false
    private var paused = false
    private var lastDiscordActive = false
    private var rpcInFlight = false
    private var pendingRelease: DispatchWorkItem?
    private var activeCallTimer: DispatchSourceTimer?
    private var healthTimer: DispatchSourceTimer?
    private var lastWallClock = Date()
    private var lastActiveSummary = ""

    init(watchOnly: Bool, menuBar: MenuBarController? = nil) {
        self.watchOnly = watchOnly
        self.menuBar = menuBar
        self.rpc = DiscordRPCClient(stateQueue: queue)
        self.config = loadConfig()
        self.lastConfigMtime = Self.configMtime()

        menuBar?.toggleMuteHandler = { [weak self] in
            self?.queue.async { self?.manualToggleMute() }
        }
        menuBar?.toggleDeafHandler = { [weak self] in
            self?.queue.async { self?.manualToggleDeaf() }
        }
        menuBar?.togglePauseHandler = { [weak self] in
            self?.queue.async { self?.togglePaused() }
        }
        menuBar?.reconnectHandler = { [weak self] in
            self?.queue.async {
                logger.log("Manual RPC reconnect requested from menu bar")
                self?.rpc.forceReconnect()
            }
        }
        menuBar?.restartHandler = { [weak self] in
            DispatchQueue.global(qos: .userInitiated).async {
                logger.log("Restart requested from menu bar")
                self?.shutdown()
                exit(0)
            }
        }
    }

    private func publishMenuBarState() {
        guard let menuBar else { return }
        let inCall = rpc.inVoiceChannel
        let shouldShow = config.menuBarEnabled && (!config.menuBarOnlyInCall || (rpc.isAuthenticated && inCall))
        let snap = MenuBarSnapshot(
            visible: shouldShow,
            connected: rpc.isAuthenticated,
            inVoice: inCall || lastDiscordActive,
            muted: (rpc.liveMute ?? false) || (rpc.liveDeaf ?? false),
            deafened: rpc.liveDeaf ?? false,
            autoMuted: ownedMute,
            paused: paused
        )
        menuBar.update(snap)
    }

    private func manualToggleMute() {
        guard rpc.isAuthenticated else { return }
        let target = !(rpc.liveMute ?? false)
        ownedMute = false
        pendingRelease?.cancel()
        pendingRelease = nil
        rpc.setMute(target) { [weak self] ok, ms in
            if ok {
                logger.log(String(format: "Manual %@ from menu bar (%.1f ms)", target ? "MUTE" : "UNMUTE", ms))
            }
            self?.publishMenuBarState()
        }
    }

    private func manualToggleDeaf() {
        guard rpc.isAuthenticated else { return }
        let target = !(rpc.liveDeaf ?? false)
        ownedMute = false
        pendingRelease?.cancel()
        pendingRelease = nil
        rpc.setDeaf(target) { [weak self] ok, ms in
            if ok {
                logger.log(String(format: "Manual %@ from menu bar (%.1f ms)", target ? "DEAFEN" : "UNDEAFEN", ms))
            }
            self?.publishMenuBarState()
        }
    }

    private func togglePaused() {
        paused.toggle()
        logger.log(paused ? "Auto-mute PAUSED from menu bar" : "Auto-mute RESUMED from menu bar")
        if paused && ownedMute && rpc.isAuthenticated && rpc.liveMute == true {
            ownedMute = false
            pendingRelease?.cancel()
            pendingRelease = nil
            rpc.setMute(false) { [weak self] _, _ in
                self?.publishMenuBarState()
            }
        } else {
            publishMenuBarState()
        }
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
            publishMenuBarState()
        }
    }

    func start() {
        if !watchOnly {
            rpc.onConnect = { [weak self] _, _, _ in
                self?.publishMenuBarState()
            }
            rpc.onVoiceChannelChange = { [weak self] inCall in
                logger.log(inCall ? "Discord voice call joined (showing menu bar icon)" : "Discord voice call left (hiding menu bar icon)")
                self?.publishMenuBarState()
            }
            rpc.onVoiceSettingsUpdate = { [weak self] mute, _ in
                guard let self else { return }
                if self.ownedMute && !self.rpcInFlight && !mute {
                    self.ownedMute = false
                    self.pendingRelease?.cancel()
                    self.pendingRelease = nil
                    logger.log("User manually unmuted Discord; cleared mute ownership")
                }
                self.publishMenuBarState()
            }
            rpc.onDisconnect = { [weak self] in
                guard let self else { return }
                self.ownedMute = false
                self.rpcInFlight = false
                self.pendingRelease?.cancel()
                self.pendingRelease = nil
                self.publishMenuBarState()
            }
            publishMenuBarState()
            rpc.start()
            logger.log("Started DiscordAutoMute (mode=Local RPC, zero Accessibility needed)")
        } else {
            logger.log("Watch mode: logging CoreAudio mic input transitions (no RPC actions)")
        }

        registerProcessListListener()

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.queue.async {
                self?.handleWake(source: "NSWorkspace.didWake")
            }
        }

        // Low-frequency (15s) health + sleep/wake clock-jump watchdog.
        let ht = DispatchSource.makeTimerSource(queue: queue)
        ht.schedule(deadline: .now() + 15.0, repeating: 15.0)
        ht.setEventHandler { [weak self] in
            guard let self else { return }
            let now = Date()
            let elapsed = now.timeIntervalSince(self.lastWallClock)
            self.lastWallClock = now
            if elapsed > 30.0 {
                self.handleWake(source: String(format: "clock-jump %.0fs", elapsed))
            } else {
                // Keep CoreAudio process cache fresh even if a process-list callback was missed.
                self.syncListenersAndEvaluate()
            }
        }
        ht.resume()
        healthTimer = ht

        queue.async {
            self.syncListenersAndEvaluate()
        }
    }

    private func registerProcessListListener() {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if let prev = listListener {
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, queue, prev)
            listListener = nil
        }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.queue.async {
                self?.syncListenersAndEvaluate()
            }
        }
        listListener = block
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, queue, block)
    }

    private func handleWake(source: String) {
        logger.log("System woke (\(source)); resyncing CoreAudio listeners and verifying RPC")
        metaCache.removeAll()
        registerProcessListListener()
        syncListenersAndEvaluate()
        if !watchOnly && rpc.isAuthenticated {
            rpc.fetchMuteState { [weak self] _ in
                self?.publishMenuBarState()
            }
            rpc.fetchSelectedVoiceChannel { [weak self] _ in
                self?.publishMenuBarState()
            }
        }
    }

    func shutdown() {
        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            wakeObserver = nil
        }
        queue.sync {
            healthTimer?.cancel()
            healthTimer = nil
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
            metaCache.removeValue(forKey: oldID)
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
            if let meta = readProcMeta(newID) {
                metaCache[newID] = meta
            }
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

    private func matchesDiscord(_ meta: CachedProcMeta) -> Bool {
        config.discordBundlePrefixes.contains { !meta.bundleID.isEmpty && meta.bundleID.hasPrefix($0) }
    }

    private func matchesTrigger(_ meta: CachedProcMeta) -> Bool {
        if matchesDiscord(meta) { return false }
        if !meta.bundleID.isEmpty,
           config.triggerBundlePrefixes.contains(where: { meta.bundleID.hasPrefix($0) })
        {
            return true
        }
        if let names = config.triggerProcessNames,
           !meta.name.isEmpty,
           names.contains(where: { meta.name.localizedCaseInsensitiveContains($0) })
        {
            return true
        }
        return false
    }

    private func evaluateState() {
        reloadConfigIfChanged()

        if watchOnly {
            guard let ids = readProcessObjectIDs() else { return }
            let active = ids.compactMap { id -> String? in
                guard readIsRunningInput(id) == true else { return nil }
                let meta = metaCache[id] ?? readProcMeta(id)
                guard let m = meta else { return nil }
                metaCache[id] = m
                return "\(m.bundleID.isEmpty ? m.name : m.bundleID)(pid=\(m.pid))"
            }.sorted().joined(separator: ", ")
            if active != lastActiveSummary {
                lastActiveSummary = active
                logger.log("MIC ACTIVE: \(active.isEmpty ? "(none)" : active)")
            }
            return
        }

        // Only query isRunningInput on relevant cached Discord & trigger objects (~10 IPCs instead of ~160).
        var reliable = true
        var discordActive = false
        var activeTriggers: [CachedProcMeta] = []

        for (id, meta) in metaCache {
            let isDisc = matchesDiscord(meta)
            let isTrig = !isDisc && matchesTrigger(meta)
            guard isDisc || isTrig else { continue }
            guard let running = readIsRunningInput(id) else {
                reliable = false
                continue
            }
            if running {
                if isDisc { discordActive = true }
                if isTrig { activeTriggers.append(meta) }
            }
        }

        let triggerActive = !activeTriggers.isEmpty
        if discordActive != lastDiscordActive {
            lastDiscordActive = discordActive
            publishMenuBarState()
        }
        setActiveCallTimer(enabled: discordActive || ownedMute)

        if !reliable {
            logger.warnRateLimited(key: "ca-unreliable", "CoreAudio input property read failed; holding state")
            return
        }

        if paused { return }

        let shouldHoldMute = triggerActive && (ownedMute || !config.requireDiscordMicActive || discordActive)

        if shouldHoldMute {
            pendingRelease?.cancel()
            pendingRelease = nil

            guard !ownedMute && !rpcInFlight else { return }
            guard rpc.isAuthenticated else {
                logger.warnRateLimited(key: "rpc-unready", "trigger active but Discord RPC not authenticated yet")
                return
            }

            let names = activeTriggers.map { $0.bundleID.isEmpty ? $0.name : $0.bundleID }.joined(separator: ", ")
            rpcInFlight = true

            // Always verify live Discord mute state right before muting (~3 ms local IPC) so state never drifts across sleep/wake.
            rpc.fetchMuteState { [weak self] liveMuted in
                guard let self else { return }
                guard let currentlyMuted = liveMuted else {
                    self.rpcInFlight = false
                    logger.warnRateLimited(key: "rpc-get-fail", "GET_VOICE_SETTINGS failed before mute")
                    return
                }
                if currentlyMuted {
                    self.rpcInFlight = false
                    logger.warnRateLimited(key: "already-muted", cooldown: 10.0, "trigger active (\(names)) but Discord is already muted; skipping")
                    return
                }
                self.rpc.setMute(true) { [weak self] ok, ms in
                    guard let self else { return }
                    self.rpcInFlight = false
                    if ok {
                        self.ownedMute = true
                        logger.log(String(format: "MUTE ON (RPC, %.1f ms) <- %@", ms, names))
                        self.publishMenuBarState()
                        self.evaluateState()
                    } else {
                        logger.warnRateLimited(key: "rpc-mute-fail", "Discord RPC SET_VOICE_SETTINGS(mute: true) failed")
                    }
                }
            }
        } else if ownedMute && !rpcInFlight {
            if pendingRelease == nil {
                let delay = max(0, config.releaseDelayMs)
                let item = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.pendingRelease = nil
                    guard self.ownedMute && !self.rpcInFlight else { return }

                    // Re-check relevant triggers fresh before unmuting.
                    for (id, meta) in self.metaCache where self.matchesTrigger(meta) {
                        let running = readIsRunningInput(id)
                        if running == nil || running == true {
                            return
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
                            self.publishMenuBarState()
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
    for _ in 0..<60 {
        var ready = false
        q.sync { ready = rpc.isAuthenticated && rpc.liveMute != nil }
        if ready {
            authed = true
            break
        }
        Thread.sleep(forTimeInterval: 0.1)
    }
    guard authed else {
        logger.log("ERROR: Could not authenticate with Discord Local RPC within 6s")
        rpc.stop()
        exit(1)
    }

    var initMute = false
    var initDeaf = false
    var initInCall = false
    q.sync {
        initMute = rpc.liveMute ?? false
        initDeaf = rpc.liveDeaf ?? false
        initInCall = rpc.inVoiceChannel
    }

    if args.contains("--status") {
        let active = (readProcessObjectIDs() ?? [])
            .compactMap { id -> String? in
                guard readIsRunningInput(id) == true, let m = readProcMeta(id) else { return nil }
                return "\(m.bundleID.isEmpty ? m.name : m.bundleID)(pid=\(m.pid))"
            }
            .joined(separator: ", ")
        logger.log("STATUS: rpc=connected inCall=\(initInCall) mute=\(initMute) deaf=\(initDeaf) activeMics=[\(active)]")
        rpc.stop()
        exit(0)
    }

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

let logPathArg: String = {
    if let idx = args.firstIndex(of: "--log-file"), idx + 1 < args.count {
        return args[idx + 1]
    }
    return FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/discord-auto-mute.log").path
}()

let watchOnly = args.contains("--watch")
let menuBar = watchOnly ? nil : MenuBarController(logFilePath: logPathArg)
let controller = AutoMuteController(watchOnly: watchOnly, menuBar: menuBar)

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

if watchOnly {
    controller.start()
    RunLoop.main.run()
} else {
    // .accessory keeps zero Dock icon (with LSUIElement=true) while enabling NSStatusItem in the menu bar and didWakeNotification.
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    controller.start()
    app.run()
}
