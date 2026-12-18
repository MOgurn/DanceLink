# DanceLink

VRChat 舞蹈房（PyPyDance / WannaDance）视频加速 + 本地视频缓存 · Windows 桌面小工具

作者：墨古灵（Mogurn） · 许可证：[MIT](LICENSE) · 发布包：见 Releases 中的 `DanceLink_v2.5.zip`
（A Windows helper that picks fast Cloudflare edge IPs for VRChat dance-room videos and caches upcoming songs locally. MIT licensed.）

> 双击启动，UAC 点「是」；退出自动清理。只作用于本机网络配置，不修改游戏文件。

## 它解决什么

舞蹈房视频放在 Cloudflare 的海外节点上，国内部分宽带/时段默认解析到的节点只有几十到几百 KB/s，而视频码率要 0.75～1.3 MB/s，于是"能出画面，播几秒就卡住"。

DanceLink 做两件事（都只影响视频，不动 VRChat 官方接口）：

1. **节点优选**：一次测 70～80 个候选 Cloudflare 节点（先 TCP 延迟预筛，再下载实测，前 5 名逐个测两次取低值），挑出当前最快且明显优于默认线路的节点写入 hosts；并给选中的 IP 加 `/32` 直连路由，绕开加速器把该网段塞进慢隧道的问题。
2. **本地视频缓存**：读取 VRChat 日志里的舞蹈房队列，把接下来 N 首（1/2/3/5/10 可调）提前整首下载到本地（4 连接分段）；轮到播放时直接从本机硬盘读，不受实时网络波动影响。两个舞蹈房都支持：
   - **PyPyDance**：`api.pypy.dance/video?id=N` → `cdn.pypy.dance/<videoId>.mp4`
   - **WannaDance**：`api.udon.dance/Api/Songs/play?id=N` → `play.udon.dance/files/...`

## 运行要求

- Windows 10 / 11（使用系统自带 PowerShell 5.1，无需安装依赖）
- 管理员权限（写 hosts、加 `/32` 路由、监听本机 80 端口）
- VRChat 默认数据目录；如改动过，窗口右上角「选择日志目录」可手动指定
- VRChat 设置里打开 **Allow Untrusted URLs**
- 同时只开一个加速器 / 代理

## 快速开始

1. 下载 Releases 里的 `DanceLink_v2.5.zip` 并解压
2. 双击 `DanceLink.vbs`，UAC 点「是」
3. 首次启动会自动测速（约 1 分钟），达标后自动写入 hosts；也可以随时点「立即测速并优选」
4. 进 PyPyDance / WannaDance 正常点歌：「视频缓存」卡片会显示接下来几首的进度（等待中 / 解析地址 / xx% · 速度 / 已缓存）
5. 播到已缓存的歌时该行显示「播放中 · 本地」，右上角「本地命中」次数 +1
6. 窗口最小化放着即可；**关闭窗口 = 退出**：删缓存、清 hosts 区块、删 `/32` 路由

## 界面

- **顶部**：管理员权限 / 自动巡检状态 / hosts 当前指向的节点
- **统计卡**：生效 IP、最佳节点速度、最近测速、下次巡检倒计时
- **节点测速**：立即测速并优选；自动巡检间隔（5/10/15/20/30/60 分钟）；切换阈值；自动巡检并切换开关；阶段提示（延迟预筛 → 下载初筛 → 逐个复测）
- **候选节点实测速度**：前 8 名条形图
- **VRChat 播放状态**：是否在播、画面当前进度、视频源、日志时间；右上角「选择日志目录」
- **视频缓存**：缓存上限下拉框、每首歌的编号/标题/进度条/状态/「删除」按钮
- **底部**：手动应用最佳节点 / 恢复 hosts（清除记录）/ 退出程序

## 缓存规则

- 只缓存队列最前面 N 首（不含正在播放的那首）
- 队列中的、正在播放的、刚起播 90 秒内的歌不会被删
- 已经离开队列（放完 / 被顶掉）的缓存自动淘汰
- 手动删除：删缓存并从列表隐藏，本次运行内不再自动重下；离开队列后再被点则按新歌处理
- VRChat 未运行时：队列视为空，停止预下载、列表清空，但已缓存文件保留到退出软件
- 关闭软件：`data\cache` 整个删除，hosts 区块与 `/32` 路由清除

## 它改了系统哪些东西（都可还原）

1. **hosts**（`C:\Windows\System32\drivers\etc\hosts`）：只改标记块内内容，原有记录不动；每次改动前备份到 `data\backups\hosts_时间.bak`

   ```
   # >>> DanceLink managed start
   <优选IP> api.pypy.dance
   <优选IP> cdn.pypy.dance
   <优选IP> api.udon.dance
   127.0.0.1 cdn.pypy.dance      (缓存服务运行时)
   127.0.0.1 play.udon.dance     (缓存服务运行时)
   # <<< DanceLink managed end
   ```

   不会修改 `api.vrchat.cloud` / `api.vrchat.com` 等 VRChat 官方域名。
2. **路由表**：为选中的视频节点 IP 加 `/32` 主机路由指向物理网关（绕开加速器对该 IP 的隧道接管）；退出/恢复 hosts 时删除。
3. **本机 80 端口**：本地缓存/中转服务（仅运行期间监听）。
4. 不上传任何数据；网络请求仅为你本机下载测速样本和缓存视频。

## 常见问题

**Q：提示「没有明显优于默认线路的节点，不改 hosts」？**
A：说明当前默认线路够快（白天常见），程序选择不动 hosts 免得帮倒忙。卡的时段再点「立即测速并优选」，或把切换阈值调低一些。

**Q：缓存服务未启动 / 80 端口被占用？**
A：常见于 IIS、某些代理或安全软件占用 80。此时自动退回纯 hosts 优选模式（不缓存）；可关掉占用 80 的程序后重开 DanceLink。

**Q：开了加速器反而慢？**
A：程序会自动给选中的 IP 加 `/32` 直连路由，并在日志写明 `已为 x.x.x.x 添加直连路由（绕开 <虚拟网卡> 的隧道，经 <物理网卡>）`。若加速器用非常规命名的虚拟网卡接管默认路由，可能识别不到，请附 `data\app.log` 反馈。VPN 的「断网保护/kill switch」会丢弃绕行包，需要关掉它或不开 DanceLink。

**Q：可以切进程加速模式吗？**
A：可以尝试：缓存下载/测速/缓存服务在独立进程中仍走 `/32` 直连；个别进程级钩子会连 VRChat 访问 `127.0.0.1` 也拦截，表现为「本地命中」一直是 0，遇到就切回路由/驱动模式。

**Q：杀毒 / SmartScreen 提示风险？**
A：未签名的 PowerShell 脚本，需要改 hosts 和开本机端口，属于敏感行为，可能被拦截。脚本完全明文可审计；选择「仍要运行」/加信任即可，介意请勿使用。

**Q：怎么彻底卸载？**
A：点「恢复 hosts（清除记录）」再关窗口；或关窗口后删除本文件夹，并检查 hosts 是否残留标记块（手动删掉那几行即可）。

**Q：能加速多少？**
A：取决于你的宽带和当时到各 Cloudflare 节点的速度，常见几 MB/s；默认节点本来就快时提升有限；宽带本身低于视频码率时工具也救不了。

**Q：支持其他舞蹈房/世界吗？**
A：缓存只识别 PyPyDance、WannaDance 的日志格式（世界更新改了格式可能失效，此时 hosts 优选仍有效）；其他世界可用 [CloudflareSpeedTest](https://github.com/XIU2/CloudflareSpeedTest) 等方式自行优选，把结果填进 `data\config.json` 的 `extraIps`。

## 边界与声明

- 免费开源工具（MIT 许可证），按「现状」提供，不保证任何可用性；使用后果自负
- 与 VRChat、Cloudflare 官方无任何关联
- 仅作用于本机网络配置，不修改游戏文件、不注入游戏进程
- 测速候选池的选段思路参考开源项目 [CloudflareSpeedTest](https://github.com/XIU2/CloudflareSpeedTest)（GPL-3.0），本工具未使用其代码，仅借鉴「先延迟筛选再下载测速 + 使用 Cloudflare 公开 IPv4 网段」的做法

## 许可证

[MIT License](LICENSE) © 2026 墨古灵 (Mogurn)

## 文件清单

| 文件 | 作用 |
|---|---|
| `DanceLink.vbs` | 启动器（双击启动，自动请求管理员权限） |
| `DanceLink.ps1` | 主程序：界面、测速调度、hosts/路由管理、日志与队列解析、缓存编排 |
| `scan.ps1` | 测速：延迟预筛 → 600KB 并发初筛 → 前 5 名逐个 3MB×2 取低值 → 默认基线 |
| `cache-server.ps1` | 本机 80 端口缓存/中转服务（Range 206、每请求独立线程） |
| `cache-dl.ps1` | 单曲下载器（udon / pypy 解析直链 + 4 连接分段下载 + 失败补段） |
| `preview.png` | 界面预览 |
| `data\` | 首次运行后生成：`config.json` 设置、`app.log` 日志、`backups`、`cache`（退出清空） |
