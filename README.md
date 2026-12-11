# DSH CLI

macOS 菜单栏应用，托管 [DeepSeek Harness](https://github.com/deepseek-ai) 的 `dsh web` 服务：启停、状态、开机自启、升级，都在一个图标里。

## 功能

- **服务管理**：启动 / 停止 / 重启 `dsh web`；状态实时刷新（未运行 / 运行中 / 启动失败 / 升级中），操作有 busy 锁，重复点击不产生重复操作。
- **意外退出感知**：应用启动时若端口上已有服务（例如上次应用退出后遗留的进程），采纳其 pid 并挂 dispatch 进程退出源，毫秒级感知崩溃；10s 慢探针兜底 hung 与漏网。
- **开机自启**：LaunchAgent plist（macOS 12 可用，不依赖 SMAppService）；应用 bundle 改名后自动修复 plist 中的可执行路径。
- **应用内升级**：`npm view` 查新版 → 重命名目录备份旧版 → 安装 → 校验 → 失败回滚备份 → 恢复升级前的运行状态；全程阶段文案进度反馈。
- **应用退出不杀服务**：服务作为独立进程继续运行，下次启动应用时采纳并继续监控。

## 性能口径（实测，macOS 12.7.6 / arm64）

- 探针为裸 socket（connect + poll + 一次 write + 有界 read），单次 0.3ms，不走 URLSession/CFNetwork。
- 菜单栏 hover 预建预布局面板，点开 0ms 冷启动顿挫。
- 关闭态 footprint ≈ 11MB，稳态 CPU ≈ 0.01s/20s，长 idle 线程 4 条。

## 要求

- macOS 12+
- Xcode Command Line Tools（swiftc 5.7+）
- Node.js / npm，且已 `npm i -g @deepseek-ai/dsh`

## 构建与运行

```bash
bash build.sh      # 产出 DSH CLI.app
open "DSH CLI.app"
```

无第三方依赖；ad-hoc 签名，无需开发者账号与额外权限。

## 结构

```
Sources/DSHCLI/
  App.swift            菜单栏图标、popover 面板、hover 预热、状态绑定
  ServiceManager.swift 服务生命周期、裸 socket 探针、foreign 采纳与退出源
  AutoLaunch.swift     LaunchAgent 开机自启与路径修复
  Upgrader.swift       升级链：查询→备份→安装→校验→回滚→恢复
  Support.swift        命令执行、版本比较等共用件
resources/             图标源文件
build.sh               swiftc 构建 + bundle 组装 + ad-hoc 签名
```

## 许可证

GPL-3.0，见根目录 [LICENSE](LICENSE)。