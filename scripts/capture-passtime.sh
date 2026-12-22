#!/usr/bin/env bash
# capture-passtime.sh —— 同步采集「真正在切换访达动画期间」的 WindowServer 600-Pass 硬件 GPU 时间戳 + Finder/WindowManager 占用（输出 <= 40 行）
# 用法：
#   bash tools/display-hidpi/capture-passtime.sh status
#   sudo bash tools/display-hidpi/capture-passtime.sh read
#   sudo bash tools/display-hidpi/capture-passtime.sh run
set -euo pipefail

SELF="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
ACTION="${1:-run}"

say() { printf '%s\n' "$*"; }
die() { printf '✘ %s\n' "$*" >&2; exit 1; }

need_root() {
  if [ "$(id -u)" -ne 0 ]; then
    die "需要 root 读取 _windowserver 沙盒日志：sudo bash ${SELF} ${ACTION}"
  fi
}

find_log() {
  local pid
  pid="$(pgrep -x WindowServer | head -1 || true)"
  [ -n "${pid}" ] || return 1
  find /private/var/folders /private/tmp /var/tmp -maxdepth 9 -name "passtime-${pid}.log" 2>/dev/null | head -1 || true
}

status() {
  local pid
  pid="$(pgrep -x WindowServer | head -1 || true)"
  say "WindowServer PID: ${pid:-未知}"
  say "nvrm610.conf NVMTL_WS_PASSTIME: $(grep '^NVMTL_WS_PASSTIME=' /Library/GPUBundles/nvmtl/nvrm610.conf 2>/dev/null || echo 未开启)"
  if [ "$(id -u)" -eq 0 ]; then
    local f
    f="$(find_log)"
    say "日志: ${f:-尚未生成}"
    [ -n "${f}" ] && say "行数: $(wc -l < "${f}")"
  fi
}

run_capture() {
  need_root
  grep -q '^NVMTL_WS_PASSTIME=1$' /Library/GPUBundles/nvmtl/nvrm610.conf 2>/dev/null \
    || die "请先启用探针模式并重启：sudo bash scripts/install-nvmtl-perf341.sh p1-profile && sudo shutdown -r now"
  local f before=0 fl0 fl1 gpu_stat
  say ">>> 2 秒后开始采集！请现在立刻开始在台前调度里连续来回切换访达..."
  sleep 2
  f="$(find_log)"
  if [ -n "${f}" ] && [ -f "${f}" ]; then
    before="$(wc -l < "${f}")"
  fi
  fl0="$(sysctl -n debug.nvaccel_iop_flips 2>/dev/null || echo 0)"
  notifyutil -p com.perf341.passtime
  local fpid wpid
  fpid="$(pgrep -x Finder | head -1 || true)"
  wpid="$(pgrep -x WindowManager | head -1 || true)"
  [ -n "${fpid}" ] && sample "${fpid}" 2 -file /tmp/finder-gpu-sample.txt >/dev/null 2>&1 &
  [ -n "${wpid}" ] && sample "${wpid}" 2 -file /tmp/wm-gpu-sample.txt >/dev/null 2>&1 &
  sleep 2.2
  wait 2>/dev/null || true
  fl1="$(sysctl -n debug.nvaccel_iop_flips 2>/dev/null || echo 0)"
  gpu_stat="$(ioreg -r -c NVAccel 2>/dev/null | grep -m1 '"PerformanceStatistics" =' | sed 's/.*"PerformanceStatistics" = //' | cut -c1-110 || true)"
  say "=== 采集窗口 (2.2s): Flips=$((fl1 - fl0)) | GPU: ${gpu_stat} ==="
  ps -Ar -o pid,pcpu,comm | sed -n '1,7p'
  read_latest "${before}"
}

read_latest() {
  need_root
  local before="${1:-0}"
  local f
  f="$(find_log)"
  [ -n "${f}" ] && [ -f "${f}" ] || die "未找到 WindowServer passtime 日志"
  local cp_log="/tmp/ws-passtime-latest.log"
  cp -f "${f}" "${cp_log}"
  chmod 644 "${cp_log}"
  local pstat_dir
  pstat_dir="$(dirname "${f}")/pstat"
  if [ -d "${pstat_dir}" ]; then
    rm -rf /tmp/ws-pstat-latest
    cp -R "${pstat_dir}" /tmp/ws-pstat-latest
    chmod -R a+rX /tmp/ws-pstat-latest
  fi
  python3 - "${cp_log}" "${before}" <<'PY'
import sys, re
from collections import defaultdict

path, before = sys.argv[1], int(sys.argv[2])
lines = open(path, encoding="utf-8", errors="ignore").read().splitlines()
psos = {}
passes = []
for i, ln in enumerate(lines):
    m = re.match(r"^ptpso vs ([0-9a-f]+) fs ([0-9a-f]+) vname=(\S+) fname=(\S+) \| (.*)$", ln)
    if m:
        psos[m.group(2)] = (m.group(4), m.group(5))
    if i >= before and ln.startswith("cb "):
        m2 = re.match(r"^cb (\d+) pass (\d+) (\d+)x(\d+) fmt (\d+) gpu_us ([0-9.]+) gap_us ([0-9.]+) fs ([0-9a-f]+) ([0-9a-f]+) ([0-9a-f]+) ([0-9a-f]+)", ln)
        if m2:
            passes.append((int(m2.group(1)), int(m2.group(2)), f"{m2.group(3)}x{m2.group(4)}", int(m2.group(5)),
                           float(m2.group(6)), float(m2.group(7)), m2.group(8), m2.group(9), m2.group(10), m2.group(11)))

if not passes:
    print(f"未捕获到新 pass（总行数 {len(lines)}，起始 {before}）")
    sys.exit(0)

if before == 0 and len(passes) > 600:
    passes = passes[-600:]

by_cb = defaultdict(list)
for p in passes: by_cb[p[0]].append(p)
tot_gpu = sum(p[4] for p in passes)
tot_gap = sum(p[5] for p in passes)
max_cb = max((sum(x[4] for x in v), len(v), k) for k, v in by_cb.items())
print(f"=== WindowServer 最新 600-Pass 硬件 GPU: {len(passes)}p / {len(by_cb)} CBs | GPU={tot_gpu/1000:.2f}ms | GAP={tot_gap/1000:.2f}ms ({100*tot_gap/max(tot_gpu+tot_gap,1):.1f}%) | 最重CB=#{max_cb[2]} ({max_cb[1]}p, {max_cb[0]/1000:.2f}ms) ===")

by_fs = defaultdict(lambda: [0, 0.0, 0.0, defaultdict(int)])
for p in passes:
    r = by_fs[p[6]]; r[0] += 1; r[1] += p[4]; r[2] += p[5]; r[3][p[2]] += 1

print("=== Top 10 最耗时 Fragment Shader (含所有 fs 槽与 NAK frag 统计) ===")
for fs, (cnt, gpu, gap, whs) in sorted(by_fs.items(), key=lambda kv: -kv[1][1])[:10]:
    fname, stats = psos.get(fs, ("?", "-"))
    frag = stats.split("| fragment:")[-1].strip() if "| fragment:" in stats else stats
    top_wh = ",".join(f"{w}*{n}" for w, n in sorted(whs.items(), key=lambda x: -x[1])[:2])
    print(f"  fs={fs} n={cnt:3d} tot={gpu/1000:5.2f}ms avg={gpu/cnt:6.1f}us | {fname[:26]:26s} | {top_wh[:16]:16s} | {frag[:44]}")

print("=== 最慢 5 个单 Pass ===")
for p in sorted(passes, key=lambda x: -x[4])[:5]:
    print(f"  cb={p[0]} p={p[1]} {p[2]} gpu={p[4]:.1f}us gap={p[5]:.1f}us fs={p[6]} {p[7]} {p[8]} {p[9]}")
PY
  python3 - <<'PY'
import re
for label, fp in [("Finder", "/tmp/finder-gpu-sample.txt"), ("WindowManager", "/tmp/wm-gpu-sample.txt")]:
    try:
        t = open(fp, encoding="utf-8", errors="ignore").read()
    except OSError:
        continue
    nv = len(re.findall(r"\(in (?:NVMTLDriver|libvulkan_nouveau\.dylib)\)", t))
    wuc = sum(int(m.group(1)) for m in re.finditer(r"(\d+)\s+[^\n]*waitUntilCompleted", t))
    sub = sum(int(m.group(1)) for m in re.finditer(r"(\d+)\s+[^\n]*nvmtl_vk_submit_finish", t))
    print(f"[{label} 2s] NVMTL/NVK_frames={nv} | waitUntilCompleted={wuc} | vk_submit_finish={sub}")
PY
}

case "${ACTION}" in
  status) status ;;
  read)   read_latest 0 ;;
  run)    run_capture ;;
  *)      die "用法: bash ${SELF} status | sudo bash ${SELF} read | sudo bash ${SELF} run" ;;
esac
