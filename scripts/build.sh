#!/usr/bin/env bash
# build.sh —— 从官方 nullmoth/nvidia-macos-driver v3.4.1 源码 + patches/nvmtl-v341-perfpack.patch 复现构建 NVMTLDriver
# 用法：
#   bash scripts/build.sh <nullmoth-v341源码目录> <Vulkan-Headers/include目录> [输出路径]
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "${HERE}/.." && pwd)"
PATCH="${ROOT}/patches/nvmtl-v341-perfpack.patch"
PATCH_757="${ROOT}/patches/upstream-pr757-icon-overlap.patch"
PATCH_756="${ROOT}/patches/upstream-pr756-tiled-copy-mips.patch"

SRC_DIR="${1:-}"
VK_INC="${2:-}"
OUT="${3:-${ROOT}/prebuilt/NVMTLDriver}"

if [ -z "${SRC_DIR}" ] || [ -z "${VK_INC}" ]; then
  echo "用法: bash $0 <nullmoth-v341源码目录> <Vulkan-Headers/include目录> [输出路径]"
  echo "示例: bash $0 /tmp/nvidia-macos-driver-3.4.1 /tmp/Vulkan-Headers/include"
  exit 1
fi

[ -d "${SRC_DIR}/plugin" ] || { echo "✘ 找不到 ${SRC_DIR}/plugin"; exit 1; }
[ -d "${VK_INC}/vulkan" ] || { echo "✘ 找不到 ${VK_INC}/vulkan"; exit 1; }
[ -f "${PATCH}" ] || { echo "✘ 找不到补丁 ${PATCH}"; exit 1; }

WORK="$(mktemp -d /tmp/nvmtl-perfpack-build.XXXXXX)"
trap 'rm -rf "${WORK}"' EXIT

echo "==> 1/4 复制干净源码并应用补丁（PerfPack + 上游 PR #757 / #756）"
cp -R "${SRC_DIR}/plugin" "${WORK}/plugin"
patch -d "${WORK}" -p1 < "${PATCH}"
[ -f "${PATCH_757}" ] && patch -d "${WORK}" -p1 < "${PATCH_757}"
[ -f "${PATCH_756}" ] && patch -d "${WORK}" -p1 < "${PATCH_756}"

echo "==> 2/4 编译 x86_64 release NVMTLDriver (minos=15.0)"
mkdir -p "$(dirname "${OUT}")"
(
  cd "${WORK}/plugin"
  xcrun clang -arch x86_64 -mmacosx-version-min=15.0 -bundle -fobjc-arc -O1 -DNVMTL_RELEASE=1 \
    -Wno-protocol -Wno-incomplete-implementation -Werror=unguarded-availability-new \
    -I"${VK_INC}" \
    -o "${OUT}" NVMTLDevice.m nvmtl_dlss.c dlss/elfhost.c dlss/lnxlibc.c \
    -framework Foundation -framework Metal -framework IOSurface -framework IOKit \
    -framework CoreFoundation -framework MetalFX -liconv
)

echo "==> 3/4 ad-hoc 签名与自检"
codesign --force --sign - "${OUT}"
otool -l "${OUT}" | awk '/minos/{print "  minos:", $2}'
strings "${OUT}" | grep -E '^(NVMTL_(FLAVOR|WS_SET_SURF_ASYNC|WS_PASSTIME)|NVRM_TSG_WS_PRIO|nvmtlBarrierOnTargets:)|mip levels of the' | sort -u | sed 's/^/  /'

echo "==> 4/4 完成"
shasum -a 256 "${OUT}"
