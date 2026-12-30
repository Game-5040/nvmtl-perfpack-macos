#!/usr/bin/env bash
# deploy-icon-overlap-fix.sh
# 部署 NullMoth v3.4.1 PerfPack P2-Async + 上游 PR #757 (玻璃图标重叠/串图修复) + PR #756 (Spotlight 图标缺失修复)
# 特性：原子替换 inode（不惊动运行中的 WindowServer）、AMFI/NMTrust 守卫、时间戳备份、写后读回校验、失败自动回滚、一键清理图标缓存。
# 用法：
#   bash tools/display-hidpi/deploy-icon-overlap-fix.sh status
#   sudo bash tools/display-hidpi/deploy-icon-overlap-fix.sh install
#   sudo bash tools/display-hidpi/deploy-icon-overlap-fix.sh rollback
set -euo pipefail

export PATH="/usr/bin:/bin:/usr/sbin:/sbin"

SELF="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
HERE="$(cd "$(dirname "$0")" && pwd)"
if [ -f "${HERE}/../prebuilt/NVMTLDriver" ]; then
  SRC_BIN="${HERE}/../prebuilt/NVMTLDriver"
else
  SRC_BIN="${HERE}/perf341/NVMTLDriver-pr757-756"
fi
DST_DIR="/Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS"
DST_BIN="${DST_DIR}/NVMTLDriver"
CONF="/Library/GPUBundles/nvmtl/nvrm610.conf"
BACKUP_ROOT="/Users/Shared/nvmtl-iconfix-backups"
LATEST_LINK="${BACKUP_ROOT}/latest"

TARGET_USER="${SUDO_USER:-$(/usr/bin/id -un)}"
REAL_HOME="$(/usr/bin/dscl . -read "/Users/${TARGET_USER}" NFSHomeDirectory 2>/dev/null | /usr/bin/awk '{print $2}' || true)"
[ -n "${REAL_HOME}" ] || REAL_HOME="${HOME}"
TS="$(/bin/date +%Y%m%d-%H%M%S)"
ACTION="${1:-status}"

say() { printf '%s\n' "$*"; }
ok()  { printf '[OK] %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

need_root() {
  if [ "$(/usr/bin/id -u)" -ne 0 ]; then
    die "需要 root 权限，请执行：sudo bash \"${SELF}\" $1"
  fi
}

check_bin() {
  local b="$1"
  local mode="${2:-standalone}"
  [ -f "${b}" ] || { printf 'ERROR: 找不到二进制：%s\n' "${b}" >&2; return 1; }
  if /usr/bin/otool -L "${b}" | /usr/bin/tail -n +2 | /usr/bin/awk '{print $1}' | /usr/bin/grep -vqE -- '^(/usr/lib/|/System/Library/)'; then
    printf 'ERROR: 安全预检失败：%s 含非系统动态库依赖\n' "${b}" >&2
    return 1
  fi
  if [ "${mode}" = "standalone" ]; then
    /usr/bin/codesign --verify --strict "${b}" >/dev/null 2>&1 || { printf 'ERROR: codesign 校验失败：%s\n' "${b}" >&2; return 1; }
  else
    local cs
    cs="$(/usr/bin/codesign -dvv "${b}" 2>&1 || true)"
    case "${cs}" in
      *Signature=*) ;;
      *) printf 'ERROR: 签名元数据缺失：%s\n' "${b}" >&2; return 1 ;;
    esac
  fi
  /usr/bin/python3 -c "import ctypes, sys; ctypes.CDLL(sys.argv[1])" "${b}" >/dev/null 2>&1 || { printf 'ERROR: dlopen 预检失败：%s\n' "${b}" >&2; return 1; }
}

check_amfi_guard() {
  local b="$1"
  local bargs cdhash_hex
  bargs="$(/usr/sbin/sysctl -n kern.bootargs 2>/dev/null || true)"
  case " ${bargs} " in
    *" amfi_get_out_of_my_way=0x1 "*|*" amfi_get_out_of_my_way=1 "*)
      ok "AMFI 守卫通过（amfi_get_out_of_my_way=0x1 已启用）"
      return 0
      ;;
  esac
  cdhash_hex="$(/usr/bin/codesign -dvvv --arch x86_64 "${b}" 2>&1 | /usr/bin/awk -F= '/^CDHash=/ && !h {h=$2} END {print h}')"
  if [ -n "${cdhash_hex}" ] && [ -f /Library/Extensions/NMTrustList.kext/Contents/Info.plist ]; then
    if /usr/bin/python3 - "${cdhash_hex}" /Library/Extensions/NMTrustList.kext/Contents/Info.plist <<'PY'
import plistlib, sys
want = bytes.fromhex(sys.argv[1])
with open(sys.argv[2], "rb") as f:
    pl = plistlib.load(f)
hashes = pl.get("IOKitPersonalities", {}).get("NMTrustList", {}).get("NMTrustCDHashes", [])
sys.exit(0 if want in hashes else 1)
PY
    then
      ok "AMFI/NMTrust 守卫通过（CDHash 在白名单内）"
      return 0
    fi
  fi
  die "AMFI 守卫拦截：当前未启用 amfi_get_out_of_my_way=0x1 且目标 CDHash 不在白名单，已中止，系统未改动"
}

has_sym() {
  local cnt
  cnt="$(/usr/bin/strings -a "$1" 2>/dev/null | /usr/bin/grep -cF -- "$2" || true)"
  [ "${cnt:-0}" -gt 0 ]
}

clear_icon_caches() {
  /bin/rm -rf /Library/Caches/com.apple.iconservices.store 2>/dev/null || true
  /usr/bin/find /private/var/folders -maxdepth 4 -name "com.apple.iconservices" -type d -exec /bin/rm -rf {} + 2>/dev/null || true
  /usr/bin/find /private/var/folders -maxdepth 4 -name "com.apple.iconservicesagent" -type d -exec /bin/rm -rf {} + 2>/dev/null || true
  /usr/bin/find /private/var/folders -maxdepth 4 -name "com.apple.dock.iconcache" -type f -delete 2>/dev/null || true
  /usr/bin/killall -9 iconservicesd iconservicesagent Spotlight Dock 2>/dev/null || true
  /bin/sleep 2
}

probe_icons() {
  local run_cmd=(/usr/bin/swift -)
  if [ "$(/usr/bin/id -u)" -eq 0 ] && [ "${TARGET_USER}" != "root" ]; then
    run_cmd=(/usr/bin/sudo -u "${TARGET_USER}" /usr/bin/swift -)
  fi
  "${run_cmd[@]}" <<'SWIFT' 2>/dev/null || say "  (图标实时抽检跳过)"
import AppKit

let apps = [
    "/System/Applications/Freeform.app",
    "/System/Applications/App Store.app",
    "/System/Applications/Photo Booth.app",
    "/System/Applications/Photos.app",
    "/System/Applications/Notes.app",
    "/System/Applications/Books.app",
]
let sz = 128
var okCount = 0
for p in apps {
    guard FileManager.default.fileExists(atPath: p) else { continue }
    let img = NSWorkspace.shared.icon(forFile: p)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: sz, pixelsHigh: sz,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .calibratedRGB, bytesPerRow: sz * 4, bitsPerPixel: 32
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    img.draw(in: NSRect(x: 0, y: 0, width: sz, height: sz), from: .zero, operation: .copy, fraction: 1.0)
    NSGraphicsContext.restoreGraphicsState()
    let ptr = rep.bitmapData!
    let buf = UnsafeBufferPointer(start: ptr, count: sz * sz * 4)
    var nzA = 0
    for i in stride(from: 0, to: buf.count, by: 4) where buf[i + 3] > 0 { nzA += 1 }
    let pass = nzA > 4000
    if pass { okCount += 1 }
    let name = (p as NSString).lastPathComponent.padding(toLength: 18, withPad: " ", startingAt: 0)
    print("  \(name) nzA=\(nzA)/\(sz * sz) \(pass ? "OK" : "EMPTY")")
}
print("  汇总: \(okCount)/\(apps.count) 正常")
SWIFT
}

cmd_status() {
  say "=== NullMoth NVMTLDriver 图标重叠修复状态 (PR #757 + #756) ==="
  local ba amfi="OFF"
  ba="$(/usr/sbin/sysctl -n kern.bootargs 2>/dev/null || true)"
  case " ${ba} " in
    *" amfi_get_out_of_my_way=0x1 "*|*" amfi_get_out_of_my_way=1 "*) amfi="amfi_get_out_of_my_way=0x1 (OK)" ;;
  esac
  say "AMFI        : ${amfi}"
  if [ -f "${DST_BIN}" ]; then
    local sha p757="NO" p756="NO" perf="NO"
    sha="$(/usr/bin/shasum -a 256 "${DST_BIN}" | /usr/bin/awk '{print $1}')"
    has_sym "${DST_BIN}" "nvmtlBarrierOnTargets:" && p757="YES"
    has_sym "${DST_BIN}" "mip levels of the" && p756="YES"
    has_sym "${DST_BIN}" "NVMTL_WS_SET_SURF_ASYNC" && perf="YES"
    say "Installed   : ${sha:0:16}… (PerfPack=${perf}, PR#757=${p757}, PR#756=${p756})"
  else
    say "Installed   : MISSING (${DST_BIN})"
  fi
  if [ -f "${SRC_BIN}" ]; then
    local ssha
    ssha="$(/usr/bin/shasum -a 256 "${SRC_BIN}" | /usr/bin/awk '{print $1}')"
    say "Staged Bin  : ${ssha:0:16}… (${SRC_BIN})"
  else
    say "Staged Bin  : MISSING (${SRC_BIN})"
  fi
  if [ -f "${CONF}" ]; then
    local fc hz
    fc="$(/usr/bin/grep -E -- '^NVMTL_FC_SPEC=' "${CONF}" | /usr/bin/tail -n 1 || echo 'NVMTL_FC_SPEC=unset')"
    hz="$(/usr/bin/grep -E -- '^NVMTL_HAZARD=' "${CONF}" | /usr/bin/tail -n 1 || echo 'NVMTL_HAZARD=unset')"
    say "nvrm610.conf: ${fc}, ${hz}"
  fi
  local bk="(none)"
  [ -L "${LATEST_LINK}" ] && bk="$(/usr/bin/readlink "${LATEST_LINK}")"
  say "Latest Bak  : ${bk}"
}

cmd_install() {
  need_root install
  [ -f "${DST_BIN}" ] || die "找不到目标 ${DST_BIN}"
  check_bin "${SRC_BIN}"
  has_sym "${SRC_BIN}" "nvmtlBarrierOnTargets:" || die "源二进制缺少 PR #757 符号"
  has_sym "${SRC_BIN}" "mip levels of the" || die "源二进制缺少 PR #756 符号"
  has_sym "${SRC_BIN}" "NVMTL_WS_SET_SURF_ASYNC" || die "源二进制缺少 PerfPack P2-Async 符号"
  check_amfi_guard "${SRC_BIN}"

  local bk=""
  if [ -L "${LATEST_LINK}" ] && has_sym "${DST_BIN}" "nvmtlBarrierOnTargets:"; then
    bk="$(/usr/bin/readlink "${LATEST_LINK}")"
    ok "保留首次原始备份（不覆盖）：${bk}"
  else
    bk="${BACKUP_ROOT}/backup-${TS}"
    /bin/mkdir -p "${bk}"
    /bin/cp -p "${DST_BIN}" "${bk}/NVMTLDriver"
    /usr/bin/shasum -a 256 "${bk}/NVMTLDriver" | /usr/bin/awk '{print $1}' > "${bk}/NVMTLDriver.sha256"
    /bin/ln -sfn "${bk}" "${LATEST_LINK}"
    ok "已备份当前 NVMTLDriver -> ${bk} (sha256=$(/bin/cat "${bk}/NVMTLDriver.sha256" | /usr/bin/cut -c1-16)…)"
  fi

  local stage="${DST_DIR}/.NVMTLDriver.new.$$"
  /usr/bin/install -o root -g wheel -m 755 "${SRC_BIN}" "${stage}"
  /usr/bin/codesign --force --sign - -i NVMTLDriver "${stage}" >/dev/null 2>&1
  if ! check_bin "${stage}" standalone; then
    /bin/rm -f "${stage}"
    die "暂存文件校验失败，已中止，原文件未改动"
  fi
  local want_sha got_sha
  want_sha="$(/usr/bin/shasum -a 256 "${stage}" | /usr/bin/awk '{print $1}')"
  /bin/mv -f "${stage}" "${DST_BIN}"
  got_sha="$(/usr/bin/shasum -a 256 "${DST_BIN}" | /usr/bin/awk '{print $1}')"
  if [ "${want_sha}" != "${got_sha}" ] || ! check_bin "${DST_BIN}" installed || ! has_sym "${DST_BIN}" "nvmtlBarrierOnTargets:"; then
    /usr/bin/install -o root -g wheel -m 755 "${bk}/NVMTLDriver" "${stage}"
    /bin/mv -f "${stage}" "${DST_BIN}"
    die "安装后读回校验失败，已自动回滚至 ${bk}"
  fi
  ok "原子替换并读回校验通过（sha256=${got_sha:0:16}…，PerfPack + PR #757 + PR #756）"

  clear_icon_caches
  ok "已清理 IconServices / Dock 脏缓存并重启 iconservicesd / iconservicesagent / Spotlight / Dock"

  say "=== 修复后图标即时抽检 (128x128) ==="
  probe_icons
  say ""
  say "说明：PR #757（RenderBox 玻璃图标重叠/串图修复）已随新 iconservicesagent 即刻生效；"
  say "      PR #756（WindowServer Spotlight mipmap 修复）将在下次注销或重启后对 WindowServer 生效。"
  say "回滚：sudo bash \"${SELF}\" rollback"
}

cmd_rollback() {
  need_root rollback
  [ -L "${LATEST_LINK}" ] || die "找不到备份链接：${LATEST_LINK}"
  local bk
  bk="$(/usr/bin/readlink "${LATEST_LINK}")"
  [ -f "${bk}/NVMTLDriver" ] || die "备份文件缺失：${bk}/NVMTLDriver"
  local stage="${DST_DIR}/.NVMTLDriver.rb.$$"
  /usr/bin/install -o root -g wheel -m 755 "${bk}/NVMTLDriver" "${stage}"
  /bin/mv -f "${stage}" "${DST_BIN}"
  if [ -f "${bk}/NVMTLDriver.sha256" ]; then
    local want got
    want="$(/bin/cat "${bk}/NVMTLDriver.sha256")"
    got="$(/usr/bin/shasum -a 256 "${DST_BIN}" | /usr/bin/awk '{print $1}')"
    [ "${want}" = "${got}" ] || die "回滚后 SHA256 不一致 (${got} != ${want})"
  fi
  check_bin "${DST_BIN}" installed
  clear_icon_caches
  ok "已原子回滚 NVMTLDriver（来源：${bk}）并刷新图标缓存"
}

case "${ACTION}" in
  status)   cmd_status ;;
  install)  cmd_install ;;
  rollback) cmd_rollback ;;
  *)        die "用法: bash \"${SELF}\" status | sudo bash \"${SELF}\" install | sudo bash \"${SELF}\" rollback" ;;
esac
