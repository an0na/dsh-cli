import Foundation

/// Upgrades the global npm install of @deepseek-ai/dsh, with a renamed-directory backup and rollback.
struct Upgrader {
    let manager: ServiceManager

    /// Call on the main thread.
    func upgrade() {
        let m = manager
        guard !m.state.busy else { return }
        let wasRunning = (m.state == .running)
        m.stop {
            guard !m.state.busy else { return }
            m.state = .upgrading("检查新版本")
            DispatchQueue.global(qos: .userInitiated).async {
                self.run(wasRunning: wasRunning)
            }
        }
    }

    private func stage(_ text: String) {
        DispatchQueue.main.async { self.manager.state = .upgrading(text) }
    }

    private func finish(restart: Bool) {
        DispatchQueue.main.async {
            if restart { self.manager.start() } else { self.manager.state = .idle }
        }
    }

    private func fail(_ title: String, _ detail: String, restart: Bool) {
        DispatchQueue.main.async {
            self.manager.state = .failed(title: title, detail: detail)
            if restart { self.manager.start() }
        }
    }

    /// Background chain: query → backup → install → verify → (rollback) → restart.
    private func run(wasRunning: Bool) {
        let m = manager
        let fm = FileManager.default
        let installDir = m.installDir
        let binDir = m.binDir
        let current = m.currentVersion

        let query = runCommand(executable: binDir + "/npm",
                               arguments: ["view", "@deepseek-ai/dsh", "version"],
                               extraPath: binDir, timeout: 20)
        let latest = query.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.code == 0, latest.contains(".") else {
            fail("升级未完成", "无法查询 npm registry，当前版本未改动。", restart: wasRunning)
            return
        }
        guard isNewerVersion(latest, than: current) else {
            stage("已是最新版本 \(current)")
            finish(restart: wasRunning)
            return
        }

        stage("备份当前版本 \(current)")
        let backupDir = installDir + ".backup-\(Int(Date().timeIntervalSince1970))"
        do {
            try fm.moveItem(atPath: installDir, toPath: backupDir)
        } catch {
            fail("升级未完成", "备份失败，当前版本未改动。\n\(error)", restart: wasRunning)
            return
        }

        stage("安装 \(latest)…")
        let install = runCommand(executable: binDir + "/npm",
                                 arguments: ["install", "-g", "@deepseek-ai/dsh@\(latest)", "--no-fund", "--no-audit"],
                                 extraPath: binDir, timeout: 600)

        stage("验证新版本")
        let installed = readVersion(at: installDir)
        if install.code == 0, installed == latest, fm.isExecutableFile(atPath: m.dshBin) {
            try? fm.removeItem(atPath: backupDir)
            DispatchQueue.main.async { m.currentVersion = latest }
            finish(restart: wasRunning)
            return
        }

        stage("安装失败，回退到 \(current)")
        if fm.fileExists(atPath: installDir) { try? fm.removeItem(atPath: installDir) }
        do {
            try fm.moveItem(atPath: backupDir, toPath: installDir)
        } catch {
            fail("回退失败", "备份保留在 \(backupDir)\n\(error)", restart: false)
            return
        }
        fail("升级失败，已回退到 \(current)", String(install.output.suffix(600)), restart: wasRunning)
    }
}
