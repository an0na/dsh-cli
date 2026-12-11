import Foundation

/// Runs a subprocess synchronously and returns (exitCode, output).
/// `timeout` (seconds) caps the run; an expired process is terminated and reported as code -1.
@discardableResult
func runCommand(executable: String, arguments: [String], extraPath: String? = nil, timeout: TimeInterval = 60) -> (code: Int32, output: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: executable)
    p.arguments = arguments
    var env = ProcessInfo.processInfo.environment
    if let extraPath {
        env["PATH"] = extraPath + ":" + (env["PATH"] ?? "/usr/bin:/bin")
    }
    p.environment = env
    let out = Pipe()
    p.standardOutput = out
    p.standardError = out
    do {
        try p.run()
    } catch {
        return (-1, "\(error)")
    }
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .utility).async {
        p.waitUntilExit()
        done.signal()
    }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    let text = String(data: data, encoding: .utf8) ?? ""
    if done.wait(timeout: .now() + timeout) == .timedOut {
        p.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) {
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        }
        return (-1, text + "\n[超时：\(Int(timeout)) 秒内未结束]")
    }
    return (p.terminationStatus, text)
}

/// Locates the dsh CLI without relying on the caller's PATH (Finder-launched apps have none).
func resolveDshPaths() -> (dshBin: String, binDir: String, installDir: String) {
    var dsh = ""
    let fm = FileManager.default
    let home = NSHomeDirectory()
    let nvmBin = home + "/.nvm/versions/node"
    if let versions = try? fm.contentsOfDirectory(atPath: nvmBin) {
        for v in versions.sorted(by: { $0.compare($1, options: .numeric) == .orderedDescending }) {
            let candidate = nvmBin + "/" + v + "/bin/dsh"
            if fm.isExecutableFile(atPath: candidate) { dsh = candidate; break }
        }
    }
    if dsh.isEmpty {
        let which = runCommand(executable: "/bin/zsh", arguments: ["-lc", "which dsh 2>/dev/null"], timeout: 10)
            .output.trimmingCharacters(in: .whitespacesAndNewlines)
        if which.hasPrefix("/") { dsh = which }
    }
    if dsh.isEmpty {
        for p in ["/opt/homebrew/bin/dsh", "/usr/local/bin/dsh"] where fm.isExecutableFile(atPath: p) {
            dsh = p
            break
        }
    }
    if dsh.isEmpty { dsh = "/usr/local/bin/dsh" } // start() reports this path in its error

    // binDir is where node/npm live: the directory the `dsh` launcher sits in.
    let binDir = (dsh as NSString).deletingLastPathComponent
    // `dsh` is a symlink into <install>/lib/bin.js; resolve it to find the package root.
    let real = URL(fileURLWithPath: dsh).resolvingSymlinksInPath().path
    var installDir = (real as NSString).deletingLastPathComponent   // .../dsh/lib
    if (installDir as NSString).lastPathComponent == "lib" {
        installDir = (installDir as NSString).deletingLastPathComponent
    } else {
        installDir = ((binDir + "/../lib/node_modules/@deepseek-ai/dsh") as NSString).standardizingPath
    }
    if !fm.fileExists(atPath: installDir + "/package.json") {
        let fallback = ((binDir + "/../lib/node_modules/@deepseek-ai/dsh") as NSString).standardizingPath
        if fm.fileExists(atPath: fallback + "/package.json") { installDir = fallback }
    }
    return (dsh, binDir, installDir)
}

/// Reads `version` from the package.json in `installDir`.
func readVersion(at installDir: String) -> String {
    guard let data = FileManager.default.contents(atPath: installDir + "/package.json"),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let v = obj["version"] as? String else { return "?" }
    return v
}

/// True when `a` is a newer semver than `b` (a pre-release ranks below the same release: 1.0.0-rc.1 < 1.0.0).
func isNewerVersion(_ a: String, than b: String) -> Bool {
    func parts(_ v: String) -> (core: [Int], pre: [String]?) {
        let pieces = v.split(separator: "-", maxSplits: 1).map(String.init)
        let core = pieces[0].split(separator: ".").map { Int($0) ?? 0 }
        let pre = pieces.count > 1 ? pieces[1].split(separator: ".").map(String.init) : nil
        return (core, pre)
    }
    let pa = parts(a), pb = parts(b)
    for i in 0..<max(pa.core.count, pb.core.count) {
        let x = i < pa.core.count ? pa.core[i] : 0
        let y = i < pb.core.count ? pb.core[i] : 0
        if x != y { return x > y }
    }
    switch (pa.pre, pb.pre) {
    case (nil, nil): return false
    case (nil, _): return true
    case (_, nil): return false
    case (let l?, let r?):
        for i in 0..<min(l.count, r.count) where l[i] != r[i] {
            if let ln = Int(l[i]), let rn = Int(r[i]) { return ln > rn }
            return l[i] > r[i]
        }
        return l.count > r.count
    }
}
