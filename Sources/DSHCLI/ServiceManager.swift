import Foundation
import Combine
import AppKit

enum ServiceState: Equatable {
    case idle
    case starting
    case running
    case restarting
    case stopping
    case failed(title: String, detail: String)
    case upgrading(String)

    /// True while a transition owns the service; every control is locked then, so repeated clicks do nothing.
    var busy: Bool {
        switch self {
        case .starting, .restarting, .stopping, .upgrading: return true
        default: return false
        }
    }

    var label: String {
        switch self {
        case .idle: return "未运行"
        case .starting: return "启动中…"
        case .running: return "运行中"
        case .restarting: return "重启中…"
        case .stopping: return "停止中…"
        case .failed(let title, _): return title
        case .upgrading: return "升级中"
        }
    }
}

/// Owns the `dsh web` child process and reports its state to the panel.
final class ServiceManager: ObservableObject {
    @Published var state: ServiceState = .idle
    @Published var currentVersion: String

    /// Fixed service port (the dsh web default); not user-configurable.
    static let port = 3080

    let dshBin: String
    let binDir: String
    let installDir: String
    let url = URL(string: "http://127.0.0.1:\(port)/")!

    private var proc: Process?
    private var expectingExit = false
    private var logTail = ""
    private var crashCount = 0
    private var monitorTimer: Timer?
    private var foreignPid: Int32 = 0
    private var foreignSource: DispatchSourceProcess?
    private var lastForeignProbe = Date.distantPast
    private var lastAdoptAttempt = Date.distantPast

    init() {
        let paths = resolveDshPaths()
        dshBin = paths.dshBin
        binDir = paths.binDir
        installDir = paths.installDir
        currentVersion = readVersion(at: installDir)
        startMonitor()
    }

    enum Probe { case ok, none, foreign }

    // MARK: health

    /// Synchronous port probe over a raw socket: connect + one write + bounded read.
    /// URLSession/CFNetwork cost four delegate queues and per-task metrics retention (53 of 63
    /// sample frames in 30 s, versus 10 for the probe body); the socket path is ~0.3 ms, no threads.
    /// Blocking (up to ~2 s on a hung listener) — call off the main thread only.
    func probe() -> Probe {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return .none }
        defer { close(fd) }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(Self.port).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 {
            guard errno == EINPROGRESS else { return .none } // refused ≡ not running
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&pfd, 1, 200) > 0 else { return .none }
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
            guard err == 0 else { return .none }
        }
        _ = fcntl(fd, F_SETFL, flags) // blocking again; the timeouts below bound send/recv
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let req = "GET / HTTP/1.1\r\nHost: 127.0.0.1:\(Self.port)\r\nConnection: close\r\nAccept: */*\r\n\r\n"
        guard req.withCString({ send(fd, $0, strlen($0), 0) }) > 0 else { return .none }
        var buf = [UInt8](repeating: 0, count: 8192)
        var body = [UInt8]()
        var sawHTTP = false
        while body.count < 4096 { // the fingerprint lives in the first body chunk; cap the read
            let n = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            if n <= 0 { break } // close, timeout (hung listener) or error ≡ no answer
            if !sawHTTP {
                guard n >= 5, buf[0] == 0x48, buf[1] == 0x54, buf[2] == 0x54, buf[3] == 0x50, buf[4] == 0x2f else { return .none }
                sawHTTP = true
            }
            body.append(contentsOf: buf[0..<n])
        }
        guard sawHTTP else { return .none }
        // The server answers unauthenticated requests with a "dsh web authentication required" body.
        // ASCII case-fold byte scan: no String alloc, no unicode lowercasing (0.603→0.010 µs measured).
        let hit = body.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            let b = raw.bindMemory(to: UInt8.self)
            guard b.count >= 3 else { return false }
            for i in 0...(b.count - 3) where (b[i] | 0x20) == 0x64 && (b[i+1] | 0x20) == 0x73 && (b[i+2] | 0x20) == 0x68 { return true }
            return false
        }
        return hit ? .ok : .foreign
    }

    private func startMonitor() {
        monitorTimer?.invalidate()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { self?.tick() }
        }
        t.tolerance = 0.15 // coalesce wakeups with the system; perception bound 1.0→1.15 s
        RunLoop.main.add(t, forMode: .common)
        monitorTimer = t
    }

    /// Picks up a service that started or stopped outside this app (a terminal `dsh web`, a crash, a `kill`).
    /// While a foreign service runs, its exit arrives through the process source; the tick only keeps
    /// a 10 s slow probe as the hang guard (process alive but not answering).
    private func tick() {
        guard proc == nil, !state.busy else { return } // our own child reports through terminationHandler
        let running = (state == .running)
        if running {
            if foreignPid == 0 { adoptForeign(); return }
            guard Date().timeIntervalSince(lastForeignProbe) >= 10 else { return }
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            // A closed port can only mean "not running": skip the HTTP round trip and the main hop.
            if !running, !self.tcpOpen() { return }
            let ok = self.probe() == .ok
            DispatchQueue.main.async {
                guard self.proc == nil else { return }
                if running { self.lastForeignProbe = Date() }
                switch (ok, self.state) {
                case (true, .idle), (true, .failed):
                    self.state = .running
                    self.adoptForeign()
                case (false, .running):
                    self.releaseForeign()
                    self.state = .idle
                default: break
                }
            }
        }
    }

    /// Adopt the foreign listener's pid once (lsof ~200 ms, off main); its exit then wakes the app
    /// instantly instead of a 1 Hz HTTP poll. Retried at most every 2 s while still unadopted.
    private func adoptForeign() {
        guard proc == nil, state == .running, foreignPid == 0 else { return }
        guard Date().timeIntervalSince(lastAdoptAttempt) >= 2 else { return }
        lastAdoptAttempt = Date()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let pids = self.listenerPIDs()
            DispatchQueue.main.async {
                guard self.proc == nil, self.state == .running, self.foreignPid == 0, let pid = pids.first else { return }
                self.foreignPid = pid
                let src = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
                src.setEventHandler { [weak self] in
                    guard let self = self, self.foreignPid == pid else { return }
                    NSLog("DSHCLI foreign exit pid=%d", pid)
                    self.releaseForeign()
                    if self.state == .running { self.state = .idle }
                }
                src.resume()
                self.foreignSource = src
                NSLog("DSHCLI foreign adopted pid=%d", pid)
            }
        }
    }

    private func releaseForeign() {
        foreignSource?.cancel()
        foreignSource = nil
        foreignPid = 0
    }

    // MARK: start / stop

    func start() {
        guard !state.busy, state != .running else { return }
        state = .starting // locks the controls before the first async step
        crashCount = 0
        // One probe decides everything: ours-already / foreign / free. A second probe here used to
        // double the round trips before the child even spawned.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let r: Probe = self.tcpOpen() ? self.probe() : .none // refused ≡ .none; skip the round trip
            DispatchQueue.main.async {
                guard self.state == .starting else { return }
                switch r {
                case .ok: // already served by an instance this app does not own
                    self.state = .running
                    self.adoptForeign()
                case .foreign:
                    self.state = .failed(title: "端口已被占用", detail: "端口 \(ServiceManager.port) 被其他程序占用，dsh web 无法监听。")
                case .none:
                    self.launch()
                }
            }
        }
    }

    private func launch() {
        guard FileManager.default.isExecutableFile(atPath: dshBin) else {
            state = .failed(title: "启动失败", detail: "未找到 dsh 可执行文件：\(dshBin)\n请确认已通过 npm 全局安装 @deepseek-ai/dsh。")
            return
        }
        logTail = ""
        let p = Process()
        p.executableURL = URL(fileURLWithPath: dshBin)
        p.arguments = ["--profile", "web", "--no-open", "--port", String(ServiceManager.port)]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = binDir + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        // Keep draining the pipe so the child never blocks on a full buffer; keep the tail for error display.
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            guard let text = String(data: data, encoding: .utf8) else { return }
            DispatchQueue.main.async {
                self?.logTail = String((self?.logTail ?? "") + text).suffix(2000).description
            }
        }
        p.terminationHandler = { [weak self] process in
            DispatchQueue.main.async { self?.handleExit(of: process) }
        }
        do {
            try p.run()
        } catch {
            state = .failed(title: "启动失败", detail: "无法启动进程：\(error)")
            return
        }
        proc = p
        pollReadiness(attempt: 0)
    }

    /// Readiness gate: a TCP connect (~1 ms) every 100 ms, then one HTTP probe to confirm it is dsh.
    /// The old loop paid a URLSession round trip every 500 ms, adding up to half a second of lag.
    private func pollReadiness(attempt: Int) {
        guard state == .starting, proc?.isRunning == true else { return } // an exit already moved the state
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let open = self.tcpOpen()
            let ok = open ? self.probe() == .ok : false // same background hop, no second queue round trip
            DispatchQueue.main.async {
                guard self.state == .starting else { return }
                if ok {
                    self.crashCount = 0
                    self.state = .running
                } else {
                    self.scheduleReadiness(attempt)
                }
            }
        }
    }

    private func scheduleReadiness(_ attempt: Int) {
        guard state == .starting else { return }
        if attempt >= 600 { // 30 s without a listener
            expectingExit = true
            proc?.terminate()
            proc = nil
            state = .failed(title: "启动失败", detail: "30 秒内服务未就绪。\n" + logTail)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.pollReadiness(attempt: attempt + 1)
        }
    }

    private func handleExit(of process: Process) {
        if proc === process { proc = nil }
        if expectingExit { // a deliberate stop; stop() owns the state transition
            expectingExit = false
            return
        }
        let detail = "退出码 \(process.terminationStatus)" + (logTail.isEmpty ? "" : "\n" + logTail)
        crashCount += 1
        guard state == .running || state == .restarting else {
            state = .failed(title: "启动失败", detail: detail)
            return
        }
        // Fixed behaviour: a service that dies on its own is restarted.
        guard crashCount <= 5 else {
            state = .failed(title: "反复退出，已停止重启", detail: "连续退出 \(crashCount) 次，不再自动重启。可点“启动”重试。\n" + detail)
            return
        }
        state = .restarting
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self, self.state == .restarting else { return }
            self.launch()
        }
    }

    func stop(completion: (() -> Void)? = nil) {
        guard !state.busy, state != .idle else {
            completion?()
            return
        }
        state = .stopping
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            self.stopBlocking()
            DispatchQueue.main.async {
                self.releaseForeign()
                self.state = .idle
                completion?()
            }
        }
    }

    func restart() {
        guard !state.busy, state == .running else { return }
        stop { [weak self] in self?.start() }
    }

    /// Terminates the service and waits for the port to close: our child, or whoever listens on it.
    /// Blocking — call off the main thread.
    func stopBlocking() {
        if let p = proc, p.isRunning {
            expectingExit = true
            // Wake on the exit itself instead of polling isRunning at 50 ms.
            let exited = DispatchSemaphore(value: 0)
            let prior = p.terminationHandler
            p.terminationHandler = { process in exited.signal(); prior?(process) }
            p.terminate()
            _ = exited.wait(timeout: .now() + 6)
            if p.isRunning {
                kill(p.processIdentifier, SIGKILL)
                p.waitUntilExit()
            }
            proc = nil
        }
        guard tcpOpen() else { return } // our child took the port with it; no lsof needed at all
        // lsof lives in /usr/sbin on macOS (there is no /usr/bin/lsof; that path silently found nothing).
        let listeners = listenerPIDs()
        guard !listeners.isEmpty else { return }
        listeners.forEach { kill($0, SIGTERM) }
        // Port closed == shutdown done. A TCP connect (~1 ms) per tick replaces an lsof spawn (~200 ms).
        for _ in 0..<500 where tcpOpen() { usleep(20_000) } // dsh shuts down gracefully; give it 10 s
        if tcpOpen() {
            listenerPIDs().forEach { kill($0, SIGKILL) }
            for _ in 0..<100 where tcpOpen() { usleep(10_000) }
        }
    }

    /// PIDs with a listening socket on the service port (empty when the port is free).
    func listenerPIDs() -> [Int32] {
        runCommand(executable: "/usr/sbin/lsof", arguments: ["-nP", "-ti", "tcp:\(ServiceManager.port)", "-sTCP:LISTEN"], timeout: 10)
            .output.split(separator: "\n").compactMap { Int32($0) }
    }

    /// True when something accepts TCP on the service port. ~1 ms, versus ~200 ms for an lsof spawn.
    private func tcpOpen() -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(ServiceManager.port).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&pfd, 1, 200) > 0 else { return false }
        var err: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
        return err == 0
    }

    func openWebUI() {
        NSWorkspace.shared.open(url)
    }
}
