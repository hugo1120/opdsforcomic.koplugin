# opdsforcomic.koplugin

KOReader 的漫画 OPDS 客户端：在线看漫画，带页面预取、两级缓存、自动裁剪、全方向旋转、双页与拆页，以及渠道/子目录快捷方式。
An OPDS client for KOReader: read comics from a server, with page prefetching, two-level caching, auto crop, 4-way rotation, two-page/split modes, and per-catalog shortcuts.

**语言 / Language:** [中文](#中文) · [English](#english) · **详细文档 / Wiki:** [GitHub Wiki](https://github.com/hugo1120/opdsforcomic.koplugin/wiki)

**当前版本 / Current version: [0.1.11](https://github.com/hugo1120/opdsforcomic.koplugin/releases/tag/0.1.11)**（2027-01-02）

---

<a id="screenshots"></a>

### 实机截图 · Screenshots

<table>
<tr>
<td width="50%"><a href="示范截图/screenshot_20260917_141119.png"><img src="示范截图/screenshot_20260917_141119.png" width="440" alt="Kobo 实机截图 1"></a></td>
<td width="50%"><a href="示范截图/screenshot_20260917_141125.png"><img src="示范截图/screenshot_20260917_141125.png" width="440" alt="Kobo 实机截图 2"></a></td>
</tr>
<tr>
<td width="50%"><a href="示范截图/screenshot_20260917_141133.png"><img src="示范截图/screenshot_20260917_141133.png" width="440" alt="Kobo 实机截图 3"></a></td>
<td width="50%"><a href="示范截图/screenshot_20260917_141140.png"><img src="示范截图/screenshot_20260917_141140.png" width="440" alt="Kobo 实机截图 4"></a></td>
</tr>
</table>

Kobo 墨水屏实机，点图看原图 · on a Kobo, tap an image for the full size.

---

<a id="中文"></a>

## 中文

完整更新记录见 [0.1.11 Release](https://github.com/hugo1120/opdsforcomic.koplugin/releases/tag/0.1.11)，详细使用手册、手势速查、快捷方式规则与架构说明见 [GitHub Wiki](https://github.com/hugo1120/opdsforcomic.koplugin/wiki)。

### 功能

从 OPDS 服务器（Suwayomi、Komga、MangaAlpha）直接看漫画，不用先下载到本地。派生自 KOReader 内置的 `opds.koplugin`，两者可同时启用。

- **彩色墨水屏（Kaleido 3 / Kobo Libra Colour）深度适配**（以下彩屏专属项在黑白屏自动隐藏，黑白屏零影响）：
  - **无曝光感均衡刷新（`GLR16 + 硬件抖动 + G2`）**：显示面板提供 `↻ 均衡 / 5页 / 3页 / 每页` 4 档彩屏刷新策略（默认 **`↻ 均衡`**），通过单帧将 `GLR16` 与 `GLRC16` 解耦，在保留 MTK 硬件 4-bit Floyd-Steinberg 抖动与 `CFA_EINK_G2` 锐利色彩的同时消除 `GLRC16` 慢速两阶段色彩曝光渐变；
  - **明暗与色彩双轴调节（S-Curve + 非线性自然饱和度）**：底栏第 5 按钮「明暗」在彩屏升级为原生双滑块 **`明暗与色彩`**（明暗 `0.5–10.0` + 饱和度 `1.0–2.5`，步长 `0.1`，带 `↺ 1.0 / 1.0` 一键重置）；采用融合 S-Curve 对比度与零裁切非线性 HSV Vibrance LUT（不糊暗部描边、不染灰白纸底），关闭自动裁剪时在后台子进程顺手完成不卡翻页；
  - **1 GB 彩屏自适应缓存与 RGB24/RGB32 流水线**：自动按屏幕类型与物理内存扩展缓存预算（解码缓存 24/60 MiB、6 槽预缩放 10/48 MiB、后台预解码 24/48 MiB、RSS 护栏 300–380 MB）；新增 RGB24/RGB32 流式 `k×k` 盒滤 + 两趟 FFI 双线性分片预缩放，以及超 8 Mpx 彩色 JPEG（TurboJPEG 原生 DCT RGB + CMYK→RGB）/ PNG / WebP 预算降采样。

- **漫画单格长按放大（Panel Zoom）**：长按画面自动识别并弹窗放大所在漫画格（破框出血或无框画面自动以按压点为中心裁出 2× 局部区域兜底）；横长条漫画格在竖屏下自动旋转 90° 撑满屏幕（显示面板提供「分格放大」与「分格横转」两个独立开关，均默认开启）；单击任意处或遥控翻页立即关闭回到整页。
- **全分辨率零卡顿翻页与后台预解**：双通道并行预取（前景快速连翻追上预取时直接**半路接力**正在下载的页，不再强杀重下；含前景解码期异步重叠预取与断网恢复自动续拉）；独立低优先级子进程后台预解码覆盖全档位中大图（PNG/WebP ≥ 1 Mpx、JPEG ≥ 1.5 Mpx，2 槽 LRU + `/tmp` 零拷贝 + 半路接力升优），关闭自动裁剪时**后台顺手完成 FFI LUT 加黑**（主线程预热降至 ~1 ms）；流式 `k×k` 盒滤（`k=1/2/4`）+ 两趟 FFI 双线性协作式分片预缩放覆盖 `0.125×–0.99×` 全比例（单帧峰值 ~16–23 ms），配合 **6 槽 / 16 MiB** 预缩放 LRU（拆页模式下学到单页不再误清前页缓存）；超大黑白 WebP 自动缩入预算进缓存；压缩数据内存缓存目标 32 MiB（至少保留两页），解码后的整页/半页缓存深度 6（单张上限 10 MiB、总计上限 20 MiB）；可选磁盘缓存默认关闭，上限 64 MiB。缓存预算不代表进程内存峰值。
- **超大图全格式低内存解码（512 MB 黑白屏）**：
  - **超大渐进式彩页 JPEG（`SOF2`）**：对超出安全 DCT 系数内存（`> 180 MiB` 且 `>= 5600×4000`）的超高清渐进彩页自动启用 HTTP 流式提前截断 DC 预览（仅下载前 ~1–4 MB，省 90%+ 流量）与无分支单 Trace ARMv7 JIT 1/8 DC 解码，100–160 Mpx 怪兽彩页（YCbCr / YCCK）秒开且不挤占相邻黑白页；原生支持 CMYK / YCCK 灰度转换与实时物理内存动态上限；
  - **超大 PNG（最高 512 Mpx / 65536）**：800 万像素以上直接 `libpng` 灰度解码并按屏幕面板尺寸（×1.15 余量）经 Leptonica `pixScaleSmooth` 原生缩小；超过 64 MiB 工作预算的巨型 PNG 自动走子进程隔离分带流式解码（4 MiB 条带，峰值内存约 15–30 MB）；当自动去白边与分格放大均关闭时自动按 1:1 屏幕视口原生解码，免除二次缩放。彩色屏与普通尺寸图片不变。
- **全方向旋转与图标化显示面板**：长按工具栏「旋转」弹出纯图标显示面板，支持 **4 向全方向旋转**（左转 90° / 0° 正向 / 右转 90° / 180° 倒置）、单页 / 双页 / 拆页、从右到左 / 从左到右、封面单页、反转翻页与分格放大/横转，选中项以图标下方短黑条指示；横向左右 90° 互切及拆页旋转均复用已有缓冲不重解。
- **手势防误触、极简工具栏与长按页码透视**：适屏状态支持左右滑动翻页，屏蔽边缘拇指微滚误判反向翻页与屏幕中部下滑误关阅读器；底部单排图标工具栏显示简洁 `当前 / 总页`，**长按页码**可弹出当前页状态卡（分辨率与像素格式、加载来源与耗时、渲染/缩放耗时、预缩放与原图缓存、实时内存；彩屏额外显示当前刷新档位与饱和度），长按「适屏」一键全刷清残影，长按「关闭」直返章节列表。
- **明暗 / 色彩调节与前光面板**：扫描发白或太暗时一键调明暗——0.5 ~ 0.9 提亮（步长 0.1）、**1.0 原样**（带一键重置）、2 ~ 10 加深（步长 1.0），支持 JPEG / PNG / GIF / WebP / SVG；彩色屏自动展开为「明暗 + 饱和度（1.0–2.5）」双调节面板。长按「明暗」打开设备自带前光面板（亮度、暖光等，无前光机型自动屏蔽）。
- **自动去白边**（默认关）。
- **渠道与子目录快捷方式（一键创建）**：
  - 任意目录放 `.opdscomic` 空文件可直达插件总列表；
  - 根书库长按或任意子目录（如「阅读历史」/ `Keep Reading` / 某漫画）左上角菜单点书签图标，可直接在当前书架目录生成直达对应渠道/子目录的 `.opdscomic` 快捷方式；文件绝不保存明文密码，自动按书库名或含端口同源复用已存凭证。
- **阅读后自动刷新进度与目录**：退出章节并等待后台进度上报完成后，自动异步刷新「阅读历史」等目录列表；书库目录右侧提供右对齐进度列（`5/20` / `✓`）。
- **Suwayomi 章节直读与长按菜单**：点章节名直接进阅读器，省掉元数据页和下载弹窗；长按章节可直达所属系列章节表、从头阅读、选页阅读或查看详情。
- **章节导航**：读到章末再往后翻直接提示续读下一章并显示章节名；工具栏长按「跳页」浏览前后各 5 章。
- **实体翻页键与手机遥控**：支持设备实体翻页键；配合下方遥控项目可用手机遥控翻页、旋转和全刷。
- **直接续读**：打开章节时优先加载记录的源页；拆页按源图保存进度，不保证恢复到同一半页。

### 配套：手机遥控翻页

[**koreader_remote_turnpages**](https://github.com/hugo1120/koreader_remote_turnpages) —— 用手机当 KOReader 的遥控器：

- **翻页**：上一页 / 下一页
- **旋转**：横竖屏切换（左手倒持看漫画时很顺手）
- **全刷**：手动消残影。墨水屏攒久了会有鬼影，这是唯一能一键清掉的办法

插件这边不用额外设置；装上遥控端、在同一局域网里连上就行。没有遥控器也不影响任何功能，实体翻页键照常可用。

### 安装

1. 从 [0.1.11 Release](https://github.com/hugo1120/opdsforcomic.koplugin/releases/tag/0.1.11) 下载 `opdsforcomic.koplugin.zip`，解压出 `opdsforcomic.koplugin` 文件夹（内含 11 个 `.lua` 文件，升级请整体覆盖）。
2. 整个文件夹覆盖放进 KOReader 的 `plugins/`：Kobo `.adds/koreader/plugins/`，Kindle `koreader/plugins/`，Android `/sdcard/koreader/plugins/`，桌面 `~/.config/koreader/plugins/`。
3. 完全退出 KOReader 再启动。

> 也可下载[当前源码 ZIP](https://github.com/hugo1120/opdsforcomic.koplugin/archive/refs/heads/main.zip)，解压后将 `opdsforcomic.koplugin-main` 改名为 `opdsforcomic.koplugin`。

### 使用

**① 填服务器地址**：文件管理器 → 扳手图标 → 搜索标签 → `OPDS catalog (Comic)` → 左上角菜单 `Add catalog`：

| 服务器 | 地址 |
|---|---|
| **Suwayomi** | `http://主机:4567/api/opds/v1.2` |
| **Komga** | `http://主机:25600/opds/v1.2/catalog` |
| **MangaAlpha** | `http://主机:25600/api/opds/v1.2` |

- 结尾不能少写：Suwayomi 与 MangaAlpha 的 `/api/opds/v1.2`、Komga 的 `/opds/v1.2/catalog`，缺一段就 404。
- **Komga 用 v1.2，不要用 v2**：v2 下 KOReader 不支持页流，预取和逐页加载会退化成整本下载。
- 用户名密码：Komga 填你的 Komga 账号；Suwayomi 开了登录保护（`AUTH_MODE=basic_auth`）才需要填。

**② 建快捷方式**：
- **总入口**：任意文件夹新建一个**空文件**，扩展名改成 `.opdscomic`（例如 `漫画.opdscomic`），在文件管理器点击即进插件书库总列表；若文件名恰好与某个书库同名（如 `azusa.opdscomic`），则直达该书库。
- **渠道 / 阅读历史直达**：在插件根目录**长按某个书库**点「创建快捷方式」，或点进任意子目录（如「阅读历史」/ `Keep Reading`）后点左上角菜单里的**书签图标**，直接在当前目录生成 `.opdscomic` 快捷方式。详见 [Wiki - 快捷方式指南](https://github.com/hugo1120/opdsforcomic.koplugin/wiki/Shortcuts)。

**③ 阅读与快捷手势**：
- 点屏幕**中间三分之一**唤出底部图标工具栏：适屏 / 旋转 / 跳页 / 裁剪 / 明暗 / 关闭；适屏下支持左右滑翻页。
- **长按漫画画面**：自动识别并弹窗放大当前漫画格（横长格自动转 90° 撑满屏幕，单击任意处或遥控翻页即关闭）；**长按底栏页码**：弹出当前页分辨率、加载/渲染耗时与缓存/内存状态卡（彩屏含刷新档位与饱和度）；**长按「适屏」**：立即全刷清残影；**长按「旋转」**：打开 4 向旋转、排版、分格放大与彩屏刷新档位面板；**长按「跳页」**：打开前后各 5 章导航；**长按「明暗」**：打开设备前光面板；**长按「关闭」**：直返章节列表。
- 「从右到左」默认开启，左开本漫画在显示面板里切换为从左到右；需要反转点按与横滑翻页方向时，在显示面板里勾选「反转翻页」。

**拆页**：有些资源把跨页存成一张横图，打开拆页后按中线切开，两页各占一屏。跳页面板与服务端进度使用原始源页号，底部进度条按实际显示屏数计算。拆页开关会保留到其他章节，识别为单页的源图仍完整显示一屏。已知短板：扫描时就转了 90° 的单页也可能被当成双页切开，遇到请关闭拆页。

> 关闭阅读界面时，插件按最后成功显示的源页在后台队列补报进度，并在上报完成后自动刷新阅读历史等目录页；本次未前进时不额外上报。双页记录画面中后一张源页，拆页记录源图编号。

### 服务端

本插件是客户端，需要你自己有一个 OPDS 服务器。以下三个都经过实机验证：

- **Suwayomi**（[github.com/Suwayomi/Suwayomi-Server](https://github.com/Suwayomi/Suwayomi-Server)）：桌面漫画服务器（Tachiyomi/Mihon 的重写），内置扩展商店，适合追连载。
- **Komga**（[komga.org](https://komga.org)）：媒体服务器，扫描你已有的漫画文件，元数据与阅读进度管理更细。
- **MangaAlpha**（[github.com/xJogger/MangaAlpha](https://github.com/xJogger/MangaAlpha)）：Komga 兼容的漫画书库服务端，纯 Go 单文件，把 115 网盘、本地/SMB 目录与多账号 WebDAV 汇入同一个书库；地址填 `http://主机:25600/api/opds/v1.2`。

### 友情链接

- 🐧 [**LinuxDO**](https://linux.do) — 技术爱好者社区
- 📚 [**MangaAlpha**](https://github.com/xJogger/MangaAlpha) — Komga 兼容的漫画书库服务端，纯 Go 单文件，直连 115 网盘 / WebDAV / 本地目录；内置本插件的 OPDS 入口，装上就能逐章读

### 许可

**AGPL-3.0**，全文见 [LICENSE](LICENSE)。派生自 KOReader 内置的 `opds.koplugin`（AGPL-3.0）。每个版本的改动见 [Release 说明](https://github.com/hugo1120/opdsforcomic.koplugin/releases)。

---

<a id="english"></a>

## English

See the [0.1.11 Release](https://github.com/hugo1120/opdsforcomic.koplugin/releases/tag/0.1.11) for the changelog and the [GitHub Wiki](https://github.com/hugo1120/opdsforcomic.koplugin/wiki) for the full guide.

### Features

Read comics straight from an OPDS server (Suwayomi, Komga, MangaAlpha) without downloading them first. A fork of KOReader's bundled `opds.koplugin`; both can be enabled at once.

- **Colour E-Ink (Kaleido 3 / Kobo Libra Colour) optimization** (all colour-specific controls are automatically hidden on monochrome displays with zero overhead):
  - **No-exposure-fade balanced refresh (`GLR16 + HW Dither + G2`)**: Display panel adds 4 colour refresh modes (`↻ Regal / 5p / 3p / 1p`, defaulting to **`↻ Regal`**); decouples `GLR16` from `GLRC16` per repaint to eliminate the slow two-stage colour exposure fade while keeping MTK hardware 4-bit Floyd-Steinberg dithering and `CFA_EINK_G2` crispness;
  - **Dual-axis Tone & Color control (S-Curve + non-linear Vibrance)**: toolbar button 5 (`Tone`) opens a native `DoubleSpinWidget` (`Tone & Color`: Gamma `0.5–10.0` + Saturation `1.0–2.5` in `0.1` steps, with one-tap `↺ 1.0 / 1.0` reset); fuses gentle S-curve contrast with a zero-clipping non-linear HSV Vibrance LUT that preserves dark ink outlines and neutral paper backgrounds, offloaded to the background `Predecode` worker when Auto-crop is off;
  - **Adaptive 1 GB colour budgets & RGB24/RGB32 pipeline**: automatically scales decoded stash (`24/60 MiB`), 6-slot prescaled LRU (`10/48 MiB`), pre-decoder (`24/48 MiB`), and RSS guards (`300–380 MB`) on 1 GB+ colour readers; adds streaming RGB24/RGB32 `k×k` box + 2-pass FFI bilinear chunked prescaling and budget downscaling for oversized (> 8 Mpx) colour JPEGs (native TurboJPEG DCT RGB + CMYK→RGB), PNGs, and WebPs.

- **Long-press manga panel zoom**: long press anywhere on a page to detect and pop up the comic panel under your finger (falls back cleanly to a centered 2× crop on borderless/bleed pages); wide horizontal panels auto-rotate 90° to fill portrait screens (independent `Panel zoom` and `Auto-rotate` toggles in the Display panel, both on by default); single tap anywhere or a remote page turn dismisses instantly.
- **All-resolution zero-stutter paging & background pre-decoding**: dual-lane parallel prefetching with **in-flight lane join** (rapid turns catching up to the prefetcher join the active download instead of killing and restarting it, plus foreground-decode overlap and automatic Wi-Fi reconnect resume); low-priority background subprocess pre-decoding across medium-to-large pages (PNG/WebP ≥ 1 Mpx, JPEG ≥ 1.5 Mpx; 2-slot LRU + anonymous `/tmp` zero-copy transfer + priority-boosted inflight join) with off-UI-thread FFI LUT gamma darkening when Auto-crop is off (~1 ms UI warm); streaming `k×k` box (`k=1/2/4`) + 2-pass FFI bilinear cooperative chunked prescaling across `0.125×–0.99×` (~16–23 ms max per UI tick) backed by a **6-slot / 16 MiB** prescaled LRU (preserved across single-page `learnSlots` updates in Split mode); oversized monochrome WebPs auto-scale into cache budgets; 32 MiB compressed RAM cache (minimum two pages) and 6-slot decoded stash (10 MiB per entry, 20 MiB total). Optional disk cache is off by default (64 MiB cap). Budgets do not cap peak process memory.
- **Low-memory decoding for giant scans (512 MB monochrome screens)**:
  - **Oversized progressive colour JPEGs (`SOF2`)**: progressive JPEGs whose full DCT coefficient buffer exceeds safe RAM (`> 180 MiB` and `>= 5600×4000`) automatically trigger HTTP early-stop DC preview streaming (downloading only the initial ~1–4 MB, saving 90%+ bandwidth) paired with a branchless single-trace ARMv7 JIT 1/8 DC decoder — turning 100–160 Mpx YCbCr/YCCK covers from 25–73 s / OOM stalls into ~1–2 s opens while leaving normal pages untouched; native CMYK/YCCK grayscale conversion and dynamic physical-RAM limits included.
  - **Oversized PNGs (up to 512 Mpx / 65536)**: PNGs above ~8 Mpx decode straight to grayscale and scale via Leptonica `pixScaleSmooth` (panel × 1.15); PNGs exceeding the 64 MiB working budget stream in 4 MiB horizontal bands inside an isolated child process (~15–30 MB peak RAM); when both Auto-crop and Panel zoom are off, decodes 1:1 to the exact screen viewport to eliminate secondary scaling. Colour screens and ordinary sizes are unaffected.
- **4-way rotation & icon-first display panel**: long press `Rotate` for an icon-first display panel with **all 4 orientations** (90° CCW / 0° upright / 90° CW / 180° upside-down), Single / Two-page / Split, RTL / LTR, Cover-first, Flip-tap, and Panel zoom / Auto-rotate toggles, with minimal bottom underline indicators. Switching 90° CW ↔ 90° CCW and rotating split spreads reuse cached buffers without re-decoding.
- **Anti-mistouch gestures, streamlined toolbar & long-press page stats**: fit-to-screen horizontal swipe page turns with outward bezel thumb-roll protection and center south-swipe accidental-close blocking; clean `current / total` page counter in the toolbar (**long press the page counter** for an on-demand popup with resolution/pixel format, load source & timing, render/scale timing, cache occupancy, live RAM, plus colour refresh mode and saturation on colour screens); long press `Scale` for an instant full refresh; long press `Close` to return straight to the chapter list.
- **Tone / Color & frontlight panel**: fix washed-out or too-dark scans — 0.5 – 0.9 brightens (step 0.1), **1.0 untouched** (with one-tap reset), 2 – 10 darkens (step 1.0), supporting JPEG / PNG / GIF / WebP / SVG; on colour screens, expands automatically into the dual `Tone & Color` dialog (`Gamma` + `Saturation 1.0–2.5`). Long press `Tone` for the device's built-in frontlight panel (brightness, warmth where available; inert on devices without a frontlight).
- **Auto margin crop** (off by default).
- **Per-catalog & subcatalog shortcuts (one-tap creation)**:
  - Any empty `.opdscomic` file opens the catalog root list (or jumps straight into a server if named after it);
  - Long press a root server (`Create shortcut`) or tap the `bookmark` icon in any subcatalog menu (such as History or Keep Reading) to generate a `.opdscomic` shortcut directly in your current FileManager folder — never storing plaintext passwords, resolving credentials by server name or exact `scheme://host:port` origin.
- **Automatic post-reading catalog refresh & progress column**: after closing a chapter and finishing background progress reporting, the current OPDS feed (including History / Keep Reading / On Deck) refreshes asynchronously; catalog entries display a right-aligned progress column (`5/20` / `✓`).
- **Suwayomi fast path & chapter hold menu**: tapping a chapter skips the metadata page and download dialog; long pressing a chapter offers 4 quick icon actions (open series chapter list / start from page 1 / choose page / details).
- **Chapter navigation**: turning past a chapter's last page offers to carry on, naming the chapter; long press `Go to` in the toolbar for five chapters either way.
- **Hardware page keys**, plus phone remote control of page turns, rotation and full refresh via the project below.
- **Direct resume**: loads the recorded source page first. Split mode saves progress by source image and may reopen on a different half of that image.

### Companion: phone remote control

[**koreader_remote_turnpages**](https://github.com/hugo1120/koreader_remote_turnpages) turns a phone into a KOReader remote:

- **Page turns** — previous / next
- **Rotate** — portrait / landscape, handy when holding the reader upside down
- **Full refresh** — clears e-ink ghosting on demand; this is the only one-tap way to do it

Nothing to configure on the plugin side: install the remote app and put both on the same network. The plugin works fine without it, and the device's own page keys keep working.

### Installation

1. Download `opdsforcomic.koplugin.zip` from the [0.1.11 Release](https://github.com/hugo1120/opdsforcomic.koplugin/releases/tag/0.1.11) and unzip it to get the `opdsforcomic.koplugin` folder (contains 11 `.lua` files; overwrite the whole folder when upgrading).
2. Overwrite the whole folder inside KOReader's `plugins/`: Kobo `.adds/koreader/plugins/`, Kindle `koreader/plugins/`, Android `/sdcard/koreader/plugins/`, desktop `~/.config/koreader/plugins/`.
3. Quit KOReader completely and start it again.

> Alternatively, download the [current source ZIP](https://github.com/hugo1120/opdsforcomic.koplugin/archive/refs/heads/main.zip) and rename the extracted `opdsforcomic.koplugin-main` folder to `opdsforcomic.koplugin`.

### Usage

**① Enter a server**: File manager → wrench icon → Search tab → `OPDS catalog (Comic)` → top-left menu `Add catalog`:

| Server | Address |
|---|---|
| **Suwayomi** | `http://host:4567/api/opds/v1.2` |
| **Komga** | `http://host:25600/opds/v1.2/catalog` |
| **MangaAlpha** | `http://host:25600/api/opds/v1.2` |

- Keep the full path — Suwayomi's and MangaAlpha's `/api/opds/v1.2`, Komga's `/opds/v1.2/catalog` return 404 if shortened.
- **On Komga use v1.2, not v2**: KOReader does not support page streaming over v2, which breaks prefetching and per-page loading.
- Credentials: Komga wants your Komga account; Suwayomi only when login protection is on (`AUTH_MODE=basic_auth`).

**② Shortcuts**:
- **Root entry**: create an **empty file** with a `.opdscomic` extension in any folder and tap it in the file manager (if named after a configured server, it jumps straight into that server).
- **Direct channel / History shortcuts**: long press a server in the root list (`Create shortcut`), or open any subcatalog (History, Keep Reading, a library, or a series) and tap the **bookmark icon** in the top-left catalog menu to save a `.opdscomic` shortcut in your current folder. See [Wiki - Shortcuts](https://github.com/hugo1120/opdsforcomic.koplugin/wiki/Shortcuts).

**③ Read & gestures**:
- Tap the **middle third** of the screen for the bottom icon toolbar: Scale / Rotate / Go to / Crop / Tone / Close. Swipe left/right to turn pages when fit-to-screen.
- **Long press the page image**: detect and pop up the comic panel under your finger (wide panels auto-rotate 90° to fill portrait screens; tap anywhere or send a remote page turn to dismiss); **long press the toolbar page counter**: inspect current page resolution, load/render timing, cache slots, and live RAM (plus colour refresh mode and saturation on colour displays); **long press `Scale`**: instant full refresh; **long press `Rotate`**: 4-way orientation, layout, panel zoom & colour refresh panel; **long press `Go to`**: chapter navigator (±5 chapters); **long press `Tone`**: device frontlight panel; **long press `Close`**: return to chapter list.
- "Right to left" is on by default; switch to LTR for left-bound books, or enable "Flip tap" to invert left/right tap and swipe directions.

**Split**: a spread stored as one landscape image is cut at the middle, so each half gets its own screen. `Go to` and server progress use original source page numbers; the bottom progress bar counts display screens. The split setting persists across chapters, and images identified as single pages remain one whole screen. Known gap: a single page stored a quarter-turn rotated may also be identified as a spread; turn the switch off for those.

> Closing the reader reports the last successfully displayed source page via a background queue if you advanced during the session, then refreshes the current feed (such as History) once the report finishes. Two-page mode reports the latter source page in the view; split mode reports the source image number.

### Server side

This plugin is the client; you need an OPDS server of your own. All three below are tested:

- **Suwayomi** ([github.com/Suwayomi/Suwayomi-Server](https://github.com/Suwayomi/Suwayomi-Server)): desktop manga server (a rewrite of Tachiyomi/Mihon) with a built-in extension store, for following ongoing series.
- **Komga** ([komga.org](https://komga.org)): a media server for comics you already have, with finer metadata and progress control.
- **MangaAlpha** ([github.com/xJogger/MangaAlpha](https://github.com/xJogger/MangaAlpha)): a Komga-compatible library server, a single pure-Go binary that folds 115 cloud drive, local/SMB folders and multi-account WebDAV into one library; use `http://host:25600/api/opds/v1.2`.

### Friend links

- 🐧 [**LinuxDO**](https://linux.do) — A community for tech enthusiasts
- 📚 [**MangaAlpha**](https://github.com/xJogger/MangaAlpha) — A Komga-compatible library server, one pure-Go binary over 115 cloud drive / WebDAV / local folders, with a built-in OPDS endpoint for this plugin

### License

**AGPL-3.0**, full text in [LICENSE](LICENSE). Derives from KOReader's bundled `opds.koplugin`, which is AGPL-3.0. Each release's [notes](https://github.com/hugo1120/opdsforcomic.koplugin/releases) list what changed.
