# nvmtl-perfpack-macos

**NullMoth NVIDIA v3.4.1 用户态 `NVMTLDriver` 零残影性能优化包（`P2-Async`）**  
面向 macOS 26 Tahoe（26.7.3 / `25G342`）+ Blackwell（RTX 5070 Laptop 12 GB 等）HiDPI 与台前调度（Stage Manager）动画流畅度深度优化。

> **致谢与来源**：
> - 上游驱动：[nullmoth/nvidia-macos-driver](https://github.com/nullmoth/nvidia-macos-driver) v3.4.1（PolyForm Noncommercial 1.0.0）+ 已合入上游修复 **[PR #757](https://github.com/nullmoth/nvidia-macos-driver/pull/757)**（macOS 26 RenderBox 玻璃图标重叠/残影修复）与 **[PR #756](https://github.com/nullmoth/nvidia-macos-driver/pull/756)**（Spotlight 图标 mipmap 修复）
> - 优化灵感参考：[Xelon233/NullMoth-PerfPack](https://github.com/Xelon233/NullMoth-PerfPack)（本项目逐行审计并剔除了其中 4 处可引发跨窗口残影的高危并发/缓存补丁，并新增硬件 TSG 优先权与 `QuartzCore` 128-Pass 异步绕过）
> - 完整机型排障档案：[Game-5040/hackintosh-hp-8f06-macos26](https://github.com/Game-5040/hackintosh-hp-8f06-macos26)

---

## 核心实测成果（RTX 5070 Laptop 12 GB · 2560×1600 @ 240 Hz · macOS 26.7.3）

在 16 GB Static BAR1 + 5 项安全缓存基线上，针对 macOS 26 Tahoe **访达台前调度（`1280×800 HiDPI @ 240 Hz`）** 的实机 A/B 对比（`scripts/probe-hidpi.sh` 5.5 秒采样）：

| 版本 / 方案 | 访达台前调度帧率 | `ws_main` `waitUntilCompleted` | `evt_waits/flip` | `Flip max` | 画面稳定性 |
|---|---:|---:|---:|---:|---|
| `P0-Stable`（去残影基线 + TSG 硬件优先权） | `32.2 fps` | `1,461`（占主线程 40%） | `75.1` | `3.16 ms` | 零残影零闪屏 |
| `P1-WS`（`P0` + `NVMTL_HAZARD=1` WindowServer） | `40.1 fps`（+25%） | `1,184` | `53.3` | `2.95 ms` | 零残影 |
| **`P2-Async`（推荐终版：`NVMTL_WS_SET_SURF_ASYNC=1` + `HAZARD=0`，禁用 `IMAGE_GRACE`）** | **`54.5 fps`（+69%）** | **`0`（彻底清零）** | **`48.2`（-36%）** | **`2.87 ms`** | **零残影零闪屏零泄漏** |
| `P2-Combo`（`P2-Async` + `NVMTL_HAZARD=1`，**已淘汰**） | `49.6 fps` | `0` | `51.4` | `3.60 ms` | CPU 升至 93.7%（`nvmtlHzRestart` 拆 Pass） |
| `P2-Fast`（`NVMTL_WS_FAST_RP=1` + `IMAGE_POOL=1`，**已淘汰**） | `37.4 fps` | `0`（`heap_zero` 阻塞 ~360） | `63.7` | `3.53 ms` | 出现轻微残影（已从补丁移除） |

---

## 包含的优化（全部在 [`patches/nvmtl-v341-perfpack.patch`](patches/nvmtl-v341-perfpack.patch) 可审计）

### 1. 原创核心优化
- **`NVMTL_WS_SET_SURF_ASYNC=1`（绕过 `QuartzCore` 非 Apple Silicon 128-Pass 同步墙）**：
  - 600-Pass 硬件 GPU 时间戳探针实测证明，RTX 5070 着色器编译完全健康（`spillM=0`, `fillM=0`, `warps=48`，满载 128-Pass CB 仅跑 `2.07–3.40 ms`）；真正卡顿源头是反汇编 `QuartzCore`（`CA::OGL::new_metal_context` / `set_surface`）发现的硬编码 **`0xe38 = 128`**——对所有不支持 `MTLGPUFamilyApple3` 的 GPU，每切 128 次离屏 Render Target 就强行调用 `finish() → [cb waitUntilCompleted]`。
  - `NVMTL_WS_SET_SURF_ASYNC=1` 在 `-[NVMTLCommandBuffer waitUntilCompleted]` 中精确限定：**仅在 `WindowServer` 进程**且调用栈精确为 **`CA::OGL::MetalContext::finish → CA::OGL::MetalContext::set_surface`** 时（首次 `dladdr` 后 2 指针原子缓存 O(1) 判定），将 `waitUntilCompleted` 降级为 `[self waitUntilScheduled]`（保持同队列 FIFO 顺序，让主线程编码与 GPU 执行并行；截屏/睡眠/读回等其他所有调用 100% 保持原样）。
- **`NVRM_TSG_WS_PRIO=1`（GPU Runlist 硬件优先级分离）**：
  - 自动赋予 `WindowServer` `HIGH` interleave + `4000 us` 时间片，普通后台/桌面 App 降为 `LOW` + `1000 us`，防止重负载 App 抢占合成器硬件队列。
- **`nvmtl_mem.h` `_g_mm` O(1) 哈希索引 + 有界压缩**：
  - 修复原版内存分配记录表无上限 O(N) 线性扫描导致的久用越卡问题。
- **开机持久化内核调优与系统项**：
  - LaunchDaemon `com.perf341.sysctl.plist` 持久化 `debug.nvrmfb_flip_latch=2` 与 `debug.nvaccel_pageoff_unlocked_wait=1`。
- **按需零开销 600-Pass 硬件 GPU 剖析探针（`NVMTL_WS_PASSTIME=1`，日常默认关闭）**：
  - 配合 `scripts/capture-passtime.sh`，通过 `VkQueryPool` + `VK_KHR_pipeline_executable_properties` 采样每 Pass 硬件耗时与 NAK 寄存器统计。

### 2. 已合入的上游图标修复（`patches/upstream-pr757-icon-overlap.patch` + `patches/upstream-pr756-tiled-copy-mips.patch`）
- **[PR #757](https://github.com/nullmoth/nvidia-macos-driver/pull/757)（根治 macOS 26 默认玻璃图标重叠/串图残影）**：`memoryBarrierWithScope:(MTLBarrierScopeRenderTargets)`、`textureBarrier` 及涉及当前附件的 `memoryBarrierWithResources:` 改为调用 `nvmtlHzRestart:NO` 结束并重载渲染通道（不受 `NVMTL_HAZARD=0` 影响），彻底解决 RenderBox 采样复用附件导致上一应用图标叠入下一应用的问题；上游 `test_target_barrier.py` 9/9 + control 全过。
- **[PR #756](https://github.com/nullmoth/nvidia-macos-driver/pull/756)（修复 Spotlight 图标丢失）**：`newTiledTextureWithDescriptor:` 在拷贝回退路径为 `RGBA16Float` / 10-bit 纹理生成完整 mipmap 层级；上游 `test_tiled_copy_mips.py` 6/6 + control 全过。

### 3. 经审计保留的零竞态优化（源自 `NullMoth-PerfPack` 思路）
- `NVMTL_IC_SLOTS` `128 → 512`（分批 64 槽过期 + 250 ms 节流，沿用官方 cookie 校验路径，减少 95%+ `IOSurface` 重复导入）
- 32 槽只读 `buffer_alias` 格式能力静态缓存
- `nvmtl.execution` 线程 `USER_INTERACTIVE` QoS + `kqueue`/`pthread_cond` 事件唤醒替代 `usleep` 轮询

### 4. 逐行审计并彻底回退的 4 处高危残影/竞态补丁
实机排查跨窗口桌面残影与冷开机锁屏双光标后，以下 4 处补丁已**全部回退至 NullMoth v3.4.1 原版安全实现**：
1. `NVMTLEventSync.m` `nvmtlSubmitAhead` 拆锁提前 `nvmtlMarkScheduled`（尚未 `sync_in`/`vkQueueSubmit` 即放行合成）
2. `nvmtl_vk.c` `nvmtl_bl_slot` 16 槽 TLS 缓存（`g_bl_epoch` 锁外递增导致并发 ABA，复用 `VkImageView*` 时贴错其他窗口纹理）
3. `NVMTL_SURF_IMG_PARK` 256 槽 `VkImage` 停放池（回收/驱逐未等 GPU fence）
4. `nvmtl_fence_pool`（引入官方 v3.4.1 未经充分验证的 `vkResetFences` 路径）

---

## 前置要求

1. 已安装 **NullMoth NVIDIA 驱动 v3.4.1**（仅支持 `3.4.1`，不改动任何 kext / EFI）。
2. **`boot-args` 已关闭 AMFI**（`amfi_get_out_of_my_way=0x1`）：替换自签 `NVMTLDriver` 必须关闭 AMFI，安装脚本内置强制检查守卫，未关闭时会直接中止以防黑屏。
3. 推荐配套：12 GB+ 显卡（如 RTX 5070 Laptop）开启 16 GB Static BAR1（`ResizeGpuBars=14` + `ResizeAppleGpuBars=-1` + `-nvrmkeepbar1`）并保留 `NVMTL_NVENCVT=1`（随航硬编）。

---

## 快速安装与回滚

```bash
# 查看当前状态（只读，不需 sudo）
bash scripts/install-nvmtl-perf341.sh status

# 一键部署推荐终版 P2-Async（自动备份官方原版至 /Library/NullMoth/backup-v341、AMFI 守卫、SHA256/dlopen 校验、失败自动回滚）
sudo bash scripts/install-nvmtl-perf341.sh p2-async && sudo shutdown -r now

# 退回纯 P0-Stable（关闭 SET_SURF_ASYNC，保留 TSG 与全部安全缓存）
sudo bash scripts/install-nvmtl-perf341.sh tune-safe && sudo shutdown -r now

# 单独为 S0ix 睡眠大显存唤醒放宽 WindowServer GPU 超时（5000ms → 30000ms，零重编，不动二进制与 EFI）
sudo bash scripts/install-nvmtl-perf341.sh wake-timeout 30000 && sudo shutdown -r now

# 一键完全还原至官方原版 NullMoth v3.4.1
sudo bash scripts/install-nvmtl-perf341.sh rollback --stock && sudo shutdown -r now
```

### 配套工具
- **就地原子更新至含 PR #757/#756 图标重叠修复版（免重启刷新玻璃图标）**：`sudo bash scripts/deploy-icon-overlap-fix.sh install`（自动备份原二进制、原子替换 inode、清理 `com.apple.iconservices.store` 并重启图标服务，支持 `rollback`）
- **修复 macOS 26 静态应用图标消失（免重启）**：`sudo bash scripts/fix-nvmtl-icons.sh apply`（强制将 `NVMTL_FC_SPEC=0` 并清除被污染的 `.fc1.*.spv` / Mesa / IconServices / Dock 缓存）
- **5 秒定量流畅度采样**：`sudo bash scripts/probe-hidpi.sh run verify`
- **重装 NullMoth/1401 后一键恢复 HiDPI 参数**（补回 `nvfbhidpi=1 nvfbhdr=1 nvfbdsr=1` + 核验 16 GB BAR1 与内屏 Override）：`sudo bash scripts/restore-hidpi-bootargs.sh apply && sudo shutdown -r now`
- **从官方 v3.4.1 源码自主复现编译**：`bash scripts/build.sh <nullmoth-v341目录> <Vulkan-Headers/include目录>`

---

## 已知边界与永久禁用项

- **永久禁用项（实测退化、泄漏或异常）**：
  - **`NVMTL_FC_SPEC=1` → macOS 26 全部静态 App 图标渲染为全透明（实测证伪，必须锁定 `NVMTL_FC_SPEC=0`）**：Vulkan Specialization Constants 路径与 macOS 26 `RenderBox` 函数常量着色器不兼容，且与 `NVMTL_FC_SPEC=0` 共用同一 `.fc1.sha256-*.spv` 磁盘缓存文件名；只要清理过系统图标缓存，重渲染就会生成损坏的 `.fc1` 着色器并向 `com.apple.iconservices.store` 写入全零透明像素（`nzA=0, nzRGB=0`）。所有配置档现已锁定 `NVMTL_FC_SPEC=0`，已踩坑机台可直接免重启运行 `sudo bash scripts/fix-nvmtl-icons.sh apply` 恢复
  - `NVMTL_IMAGE_GRACE=1` → **严重 8 GB 显存泄漏（上游 NullMoth v3.4.1 `nvmtl_vk.c` Bug）**：`nvmtl_vk_pre_open()` 为 pre-submit prologue 增加 `g_cmd_begun++`，但 `nvmtl_vk_submit_finish()` 退休 `pre->cb` 时未调用 `nvmtl_life_abandon()`，导致 `nvmtl_grace_seq_locked()` 里的 `pending` 永久递增、死图回收队列 `g_grace_head` 彻底卡死，实测 `WindowServer` 35 分钟漏光 `7,930 MB` VRAM，引发多窗口 `IOSurface` 导入失败变成全透明空壳或暗灰白板；禁用后显存稳定在 ~1 GB、0 泄漏
  - `NVMTL_IMAGE_LAYOUT_GENERAL=1` → 桌面闪屏与更严重卡顿
  - `NVMTL_HAZARD=1`（WindowServer）→ `nvmtlHzRestart` 拆出额外空 Pass，帧率反降且 CPU 升至 93%+
  - `NVMTL_IMAGE_POOL=1` → 扩池触发 `nvmtl_vk_heap_zero → vkWaitForFences`，直接在 `ws_main_thread` 上同步阻塞
  - `NVK_HUGEPAGE=1` → 特定场景下引起画面异常
- **双 Liquid Glass 窗口上限**：在 macOS 26 台前调度中同时切换两个重度原生 Liquid Glass 窗口（如访达 ↔ Safari，即便 Safari 为空白页），`marks/flip` 会由 `12.3` 升至 `19.5`（+59%）直接吃满 100% GPU；若追求全场景满帧，可在「系统设置 → 辅助功能 → 显示」开启「降低透明度」。
- **S0ix 大显存唤醒超时防护（`NVRM_FLUSH_TIMEOUT_MS=30000`）**：当显存占用 >2 GB 且开启 S0ix 睡眠（如 [`s0ix-sleep-macos`](https://github.com/Game-5040/s0ix-sleep-macos)）时，`NVRM` 唤醒恢复显存耗时可达 4–10 s，极易触发 `NVMTLDriver` 给 `WindowServer` 默认 5000 ms 的 `vkWaitForFences` 超时并报 `VK_ERROR_DEVICE_LOST (-4)` 崩回登录屏。反汇编实证 `/Library/GPUBundles/nvmtl/nvrm610.conf` 原生支持 `NVRM_FLUSH_TIMEOUT_MS=30000`（现已默认写入全部配置档，亦可运行 `wake-timeout 30000` 单独配置，重启生效）。
- **预编译文件校验**：见 [`prebuilt/SHA256SUMS.txt`](prebuilt/SHA256SUMS.txt)。

---

## 许可证

- `scripts/*` 与文档采用 **MIT License**；
- `patches/nvmtl-v341-perfpack.patch` 与 `prebuilt/NVMTLDriver` 为 NullMoth v3.4.1 衍生品，遵循上游 **PolyForm Noncommercial License 1.0.0**（详见 [LICENSE](LICENSE) 与 [LICENSE-UPSTREAM-POLYFORM.md](LICENSE-UPSTREAM-POLYFORM.md)）。
