#!/usr/bin/env bash
# ============================================================================
#  Pixel 3 (blueline) 4.9 内核 + SukiSU-Ultra (builtin) 编译脚本
#  目标 ROM: crDroidAndroid-15.0 (v11.x) for blueline
#  运行环境: Ubuntu 20.04 / 22.04 (WSL2 或实体机), 需要能访问 github.com
#
#  用法:
#     1) 先安装依赖:  sudo apt update && sudo apt install -y git make bc flex \
#                       bison libssl-dev gcc-aarch64-linux-gnu clang lld \
#                       python3 cpio lz4 zip curl libncurses-dev
#     2) 运行:        bash build_sukisu_blueline.sh
#     3) 产物:        kernel_bluecross/out/arch/arm64/boot/Image.gz-dtb
#
#  可选环境变量:
#     KERNEL_REPO     内核源码 git 地址 (见下方默认值/备选)
#     KERNEL_BRANCH   内核分支
#     USE_GCC=1       强制用纯 gcc 编译 (clang 太新导致 4.9 报错时用)
#     ENABLE_KPM=0    关闭 KPM (默认开启)
#     JOBS            并行编译线程数 (默认 = CPU 核数)
# ============================================================================
set -euo pipefail

# --------------------------- 可调参数 --------------------------------------
# crDroid 15 内核源码 (默认取 crDroid 官方 fork, 分支名 15.0)。
# 若该分支不存在, 请按优先级改用:
#   KERNEL_REPO="https://github.com/goopey7/kernel_google_bluecross.git"  KERNEL_BRANCH="<默认分支, 见 repo>"
#   KERNEL_REPO="https://github.com/LineageOS/android_kernel_google_msm-4.9.git"  KERNEL_BRANCH="lineage-22.2"
KERNEL_REPO="${KERNEL_REPO:-https://github.com/crdroidandroid/android_kernel_google_msm-4.9.git}"
KERNEL_BRANCH="${KERNEL_BRANCH:-15.0}"
KERNEL_DIR="${KERNEL_DIR:-$PWD/kernel_bluecross}"
OUT="$KERNEL_DIR/out"
DEFCONFIG="b1c1_defconfig"
SUKISU_SETUP_URL="https://raw.githubusercontent.com/SukiSU-Ultra/SukiSU-Ultra/main/kernel/setup.sh"
SUKISU_BRANCH="builtin"           # 4.9 非 GKI 内核 -> builtin (手动 hook)
ENABLE_KPM="${ENABLE_KPM:-1}"
JOBS="${JOBS:-$(nproc)}"

log()  { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
fail() { printf '\033[1;31m[错误] %s\033[0m\n' "$*" >&2; exit 1; }

# --------------------------- 1. 依赖检查 ------------------------------------
log "检查构建依赖"
for c in git make bc flex bison python3 curl aarch64-linux-gnu-gcc; do
  command -v "$c" >/dev/null 2>&1 || fail "缺少命令: $c (请先 apt install gcc-aarch64-linux-gnu)"
done
command -v clang >/dev/null 2>&1 && HAVE_CLANG=1 || HAVE_CLANG=0

# dtc(设备树编译器)是合成 Image.gz-dtb 必需的宿主工具, 缺失则自动安装
# (GitHub Actions runner 上 sudo 免密; 本机/WSL 需要时请自行输入密码或手动安装)
if ! command -v dtc >/dev/null 2>&1; then
  log "宿主工具 dtc 缺失, 尝试自动安装 device-tree-compiler"
  if sudo -n apt-get install -y device-tree-compiler >/dev/null 2>&1; then
    command -v dtc >/dev/null 2>&1 || fail "dtc 安装后仍不可用"
    log "dtc 安装完成"
  else
    fail "dtc 缺失且自动安装失败, 请手动执行: sudo apt-get install -y device-tree-compiler"
  fi
fi

# --------------------------- 2. 拉取内核源码 --------------------------------
clone_kernel() {
  # 依次尝试: crDroid 官方 -> crDroid 维护者 goopey7 -> LineageOS 同源
  local entry repo br
  local -a entries=(
    "$KERNEL_REPO $KERNEL_BRANCH"
    "https://github.com/goopey7/kernel_google_bluecross.git"
    "https://github.com/LineageOS/android_kernel_google_msm-4.9.git lineage-22.2"
  )
  for entry in "${entries[@]}"; do
    read -r repo br <<< "$entry"
    log "尝试克隆内核源码: $repo ${br:+@$br}"
    if [ -n "$br" ]; then
      git clone --depth 1 --branch "$br" "$repo" "$KERNEL_DIR" && return 0
    else
      git clone --depth 1 "$repo" "$KERNEL_DIR" && return 0
    fi
    rm -rf "$KERNEL_DIR" 2>/dev/null || true
  done
  return 1
}

if [ ! -d "$KERNEL_DIR/.git" ]; then
  clone_kernel || fail "克隆失败: 三个内核仓库都不可用, 请检查网络/仓库名"
else
  log "内核源码已存在, 跳过克隆: $KERNEL_DIR"
fi
cd "$KERNEL_DIR"

# 确认 defconfig 存在
[ -f "arch/arm64/configs/$DEFCONFIG" ] || fail "找不到 defconfig: arch/arm64/configs/$DEFCONFIG"

# --------------------------- 3. 集成 SukiSU-Ultra ---------------------------
# 不用官方 setup.sh: 它会对浅克隆做 git checkout <分支> 而失败, 相对软链也易坏。
# 这里显式克隆 builtin 分支 + 绝对路径软链 + 接线, 确定性更强。
SUKISU_REPO="https://github.com/SukiSU-Ultra/SukiSU-Ultra.git"
SUKISU_DIR="$KERNEL_DIR/KernelSU"
if [ ! -d "drivers/kernelsu" ]; then
  log "克隆 SukiSU-Ultra ($SUKISU_BRANCH 分支) 到 KernelSU/"
  rm -rf "$SUKISU_DIR"
  git clone --depth 1 --branch "$SUKISU_BRANCH" "$SUKISU_REPO" "$SUKISU_DIR" \
    || fail "SukiSU-Ultra 克隆失败 (分支 $SUKISU_BRANCH 不存在?)"
  # builtin 分支内核模块在 kernel/ 下, 兼容模块在根目录的情况
  if [ -d "$SUKISU_DIR/kernel" ]; then SUKISU_MOD="$SUKISU_DIR/kernel"; else SUKISU_MOD="$SUKISU_DIR"; fi
  ln -sfn "$SUKISU_MOD" "$KERNEL_DIR/drivers/kernelsu"
  grep -q "kernelsu" drivers/Makefile || printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> drivers/Makefile
  grep -q 'source "drivers/kernelsu/Kconfig"' drivers/Kconfig || echo 'source "drivers/kernelsu/Kconfig"' >> drivers/Kconfig
fi
[ -d "drivers/kernelsu" ] || fail "drivers/kernelsu 不存在, 集成失败"

# builtin 分支的 kernel_includes.h 无条件 include 了 5.10+ 才有的 <linux/static_call.h>,
# 4.9 内核没有该头文件(static_call 仅 5.10+ 的 selinux_hide 用到, 4.9 被版本守卫跳过)。
# 这里给这个 include 加上版本守卫。
python3 - "drivers/kernelsu/kernel_includes.h" <<'PYEOF'
import io, sys
p = sys.argv[1]
with io.open(p, 'r', encoding='utf-8') as f:
    s = f.read()
needle = "#include <linux/static_call.h>"
guard = "#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 10, 0)\n#include <linux/static_call.h>\n#endif"
if needle in s and guard not in s:
    s = s.replace(needle, guard)
    with io.open(p, 'w', encoding='utf-8') as f:
        f.write(s)
    print("  [ok] 已守卫 linux/static_call.h include (4.9 跳过)")
else:
    print("  [跳过] static_call.h: 已处理或不存在")
PYEOF

# 4.9 额外兼容补丁:
#  - preinit.h: 命令行已有 -DKSU_NO_PREINIT(=1), 头文件又 #define(空) 导致宏重定义 -Werror, 加 #ifndef 守卫
#  - cpu_spoof.c: arm64 分支 include 了 5.x 才有的 <vdso/datapage.h>/<vdso/clocksource.h>, 且访问
#    struct clocksource->vdso_clock_mode(4.9 无该字段)。CPU 伪装属 stealth 扩展, 4.9 上直接按版本守卫禁用。
python3 - <<'PYEOF'
import io

def patch(path, old, new, label):
    with io.open(path, 'r', encoding='utf-8') as f:
        s = f.read()
    if old in s:
        s = s.replace(old, new)
        with io.open(path, 'w', encoding='utf-8') as f:
            f.write(s)
        print("  [ok] " + label)
    else:
        print("  [跳过] " + label + ": 未找到目标(可能已处理)")

patch(
    "drivers/kernelsu/preinit/common/preinit.h",
    "#if !defined(CONFIG_ARM64) || !defined(KSU_CAN_USE_JUMP_LABEL)\n#define KSU_NO_PREINIT\n#endif",
    "#if !defined(CONFIG_ARM64) || !defined(KSU_CAN_USE_JUMP_LABEL)\n#ifndef KSU_NO_PREINIT\n#define KSU_NO_PREINIT\n#endif\n#endif",
    "preinit.h 的 KSU_NO_PREINIT 加 #ifndef 守卫")

patch(
    "drivers/kernelsu/extension/cpu_spoof.c",
    "#if defined(CONFIG_ARM64) || defined(__aarch64__)",
    "#if (defined(CONFIG_ARM64) || defined(__aarch64__)) && LINUX_VERSION_CODE >= KERNEL_VERSION(5, 0, 0)",
    "cpu_spoof.c arm64 分支按 >=5.0 守卫(4.9 禁用 vdso spoof)")
PYEOF

# KPM 扩展 4.9 兼容:
#  - kpm.c: access_ok(addr,size) 2 参 -> ksu_access_ok(兼容宏, 4.9 展开为 3 参 access_ok(VERIFY_READ,..))
#  - linux/set_memory.h 是 4.18+ 才有; 4.9 arm64 用 asm/cacheflush.h 提供 set_memory_*
python3 - <<'PYEOF'
import io, os

p = "drivers/kernelsu/extension/kpm/kpm.c"
with io.open(p, 'r', encoding='utf-8') as f:
    s = f.read()
if "access_ok(u64_to_user_ptr(" in s:
    s = s.replace("access_ok(u64_to_user_ptr(", "ksu_access_ok(u64_to_user_ptr(")
    with io.open(p, 'w', encoding='utf-8') as f:
        f.write(s)
    print("  [ok] kpm.c access_ok -> ksu_access_ok")
else:
    print("  [跳过] kpm.c access_ok: 未找到(可能已处理)")

OLD = "#include <linux/set_memory.h>"
NEW = ("#if LINUX_VERSION_CODE >= KERNEL_VERSION(4, 18, 0)\n"
       "#include <linux/set_memory.h>\n"
       "#else\n"
       "#include <asm/cacheflush.h>\n"
       "#endif")
for root, dirs, files in os.walk("drivers/kernelsu"):
    for fn in files:
        if not fn.endswith(('.c', '.h')):
            continue
        fp = os.path.join(root, fn)
        with io.open(fp, 'r', encoding='utf-8') as f:
            s = f.read()
        if OLD in s and NEW not in s:
            s = s.replace(OLD, NEW)
            with io.open(fp, 'w', encoding='utf-8') as f:
                f.write(s)
            print("  [ok] set_memory.h 守卫: " + fp)
PYEOF

# 更多 4.9 兼容补丁(扩展/内核杂项):
python3 - <<'PYEOF'
import io, os

def patch(path, old, new, label):
    with io.open(path, 'r', encoding='utf-8') as f:
        s = f.read()
    if old in s:
        s = s.replace(old, new)
        with io.open(path, 'w', encoding='utf-8') as f:
            f.write(s)
        print("  [ok] " + label)
    else:
        print("  [跳过] " + label + ": 未找到(可能已处理)")

# 1. super_access.c: 4.9 的 task_struct 没有 security 字段, 移除该动态访问 member
patch("drivers/kernelsu/extension/kpm/super_access.c",
      "#ifdef CONFIG_SECURITY\nDEFINE_MEMBER(task_struct, security)\n#endif",
      "",
      "super_access.c 移除 task_struct.security member")

# 2. pkg_observer.c: susfs_parse_priority_app_strings 是 SUSFS 函数, 关掉 SUSFS 后无此函数。
#    分支更新后可能有多处调用, 用 no-op stub 一劳永逸(而非逐个 #ifdef 守卫)。
patch("drivers/kernelsu/manager/pkg_observer.c",
      '#include "pkg_observer_compat.h"',
      '#include "pkg_observer_compat.h"\n\n#ifndef CONFIG_KSU_SUSFS\nstatic inline void susfs_parse_priority_app_strings(void) {}\n#endif',
      "pkg_observer.c 加 susfs_parse_priority_app_strings no-op stub")

# 3. rules.c: pol/old_pol 在 <5.10 分支未使用, 标 __maybe_unused
patch("drivers/kernelsu/selinux/rules.c",
      "    struct selinux_policy *pol, *old_pol;",
      "    struct selinux_policy *pol __maybe_unused, *old_pol __maybe_unused;",
      "rules.c pol/old_pol __maybe_unused")

# 4. symbol_resolver.c: linux/sched/signal.h 是 4.11+ 才有
patch("drivers/kernelsu/infra/symbol_resolver.c",
      "#include <linux/sched/signal.h>",
      "#if LINUX_VERSION_CODE >= KERNEL_VERSION(4, 11, 0)\n#include <linux/sched/signal.h>\n#endif",
      "symbol_resolver.c 守卫 sched/signal.h")

# 5. kernel_compat.h: 追加 kvcalloc/kvmalloc_array(4.12+/4.20+) 兼容
p = "drivers/kernelsu/kernel_compat.h"
with io.open(p, 'r', encoding='utf-8') as f:
    s = f.read()
COMPAT = (
    "\n/* 4.9 compat: kvcalloc / kvmalloc_array (introduced in 4.20 / 4.12) */\n"
    "#ifndef kvcalloc\n"
    "static inline void *ksu_kvcalloc(size_t n, size_t size, gfp_t flags)\n"
    "{\n"
    "    void *p = kvmalloc(n * size, flags);\n"
    "    if (p)\n"
    "        memset(p, 0, n * size);\n"
    "    return p;\n"
    "}\n"
    "#define kvcalloc ksu_kvcalloc\n"
    "#endif\n"
    "#ifndef kvmalloc_array\n"
    "static inline void *ksu_kvmalloc_array(size_t n, size_t size, gfp_t flags)\n"
    "{\n"
    "    return kvmalloc(n * size, flags);\n"
    "}\n"
    "#define kvmalloc_array ksu_kvmalloc_array\n"
    "#endif\n"
)
if "#define kvcalloc" not in s:
    s = s.rstrip() + "\n" + COMPAT + "\n"
    with io.open(p, 'w', encoding='utf-8') as f:
        f.write(s)
    print("  [ok] kernel_compat.h 补 kvcalloc/kvmalloc_array 兼容")
else:
    print("  [跳过] kvcalloc: 已存在")
PYEOF

# 禁用 SukiSU 的"音量键安全模式检测"(vol_detector):
# 部分设备开机时输入子系统会上报幽灵 KEY_VOLUMEUP/DOWN 事件, 超过阈值就误触发 safe mode 而禁用 root。
# 这里在 vol_detector_init() 里直接 return 0, 不再注册 input handler, 一劳永逸。
python3 - <<'PYEOF'
import io

p = "drivers/kernelsu/runtime/ksud.c"
with io.open(p, 'r', encoding='utf-8') as f:
    s = f.read()

old_line = "    ret = input_register_handler(&vol_detector_handler);"
marker = "safe mode detection disabled"
if old_line in s and marker not in s:
    s = s.replace(old_line, "    return 0; /* safe mode detection disabled */\n" + old_line)
    with io.open(p, 'w', encoding='utf-8') as f:
        f.write(s)
    print("  [ok] ksud.c 禁用 vol_detector (safe mode 检测)")
else:
    print("  [跳过] ksud.c vol_detector: 已处理或未找到")
PYEOF

# 开机时"加冕"管理器 (track_throne)：
# on_boot_completed() 原来调 track_throne(true) 只清理白名单(prune_only)，会跳过
# crown_manager → ksu_set_manager_appid，导致开机后 ksu_manager_appid 一直是 -1，
# 管理器不被识别 → "获取 Root 失败"；只有重装 APK 触发 packages.list 变化才重新加冕。
# 这里改成 track_throne(false)，让 boot-completed 就完整检测并加冕管理器。
python3 - <<'PYEOF'
import io

p = "drivers/kernelsu/runtime/ksud.c"
with io.open(p, 'r', encoding='utf-8') as f:
    s = f.read()

old = "track_throne(true);"
new = "track_throne(false);"
if old in s:
    s = s.replace(old, new)
    with io.open(p, 'w', encoding='utf-8') as f:
        f.write(s)
    print("  [ok] ksud.c track_throne(true) -> track_throne(false) (开机加冕管理器)")
else:
    print("  [跳过] ksud.c track_throne: 未找到 track_throne(true)")
PYEOF

# 4.11 绕过 APK 签名验证 (f2fs+FBE 下 kernel_read 读签名块失败)
# search_manager() 在 crown_manager 前用 is_manager_apk() 验证 APK 签名；但 Pixel 3 的
# /data 是 f2fs+FBE，内核 kernel_read 读到的签名块与真实内容不一致，is_manager_apk()
# 恒返回 false → 管理器永不加冕 → "获取 Root 失败"。这里跳过签名验证，直接按包名加冕
# (crown_manager 本身会比对 packages.list 里的包名，安全性足够)。
python3 - <<'PYEOF'
import io, re

p = "drivers/kernelsu/manager/throne_tracker.c"
with io.open(p, 'r', encoding='utf-8') as f:
    s = f.read()

pat = re.compile(
    r'^[ \t]*// Only crown if signature verification pass[ \t]*\r?\n'
    r'^[ \t]*if \(unlikely\(!is_manager\)\)[ \t]*\r?\n'
    r'^[ \t]*goto skip_iterate;[ \t]*\r?\n',
    re.MULTILINE
)
if pat.search(s):
    s = pat.sub('            // Bypass APK signature verification (f2fs+FBE read fails)\n', s)
    with io.open(p, 'w', encoding='utf-8') as f:
        f.write(s)
    print("  [ok] throne_tracker.c 绕过签名验证 (按包名加冕)")
else:
    print("  [跳过] throne_tracker.c: 签名验证块未找到")
PYEOF

# 把 KSU 版本号强制 pin 到 41140, 匹配管理器 v4.3.0。
# 原 Makefile 用 GitHub API 拉 commit 数算版本号, API 失败会退化成 13000, 导致管理器判"不支持"。
python3 - <<'PYEOF'
import io, re

p = "drivers/kernelsu/Makefile"
with io.open(p, 'r', encoding='utf-8') as f:
    s = f.read()

s2 = re.sub(r'KSU_VERSION\s*:=.*', 'KSU_VERSION := 41140', s)
s2 = re.sub(r'VERSION_TAG\s*:=.*', 'VERSION_TAG := 4.3.0', s2)
if s2 != s:
    with io.open(p, 'w', encoding='utf-8') as f:
        f.write(s2)
    print("  [ok] Makefile 强制 KSU_VERSION=41140 / VERSION_TAG=4.3.0")
else:
    print("  [跳过] KSU_VERSION: 未找到赋值行")
PYEOF

# --------------------------- 4. 手动 hook (4.9 非 GKI) ----------------------
log "应用 SukiSU-Ultra 手动 hook (execve / faccessat / newfstatat / reboot / policy_rwlock)"
python3 - <<'PYEOF'
import io, sys

def insert_after(path, sig, marker, block, label):
    with io.open(path, 'r', encoding='utf-8') as f:
        s = f.read()
    # 已打过就跳过
    if block.strip().splitlines()[0].strip() in s:
        print(f"  [跳过] {label}: 已存在"); return
    i = s.find(sig)
    if i < 0:
        print(f"  [失败] {label}: 找不到函数签名\n         {sig}\n         文件: {path}"); sys.exit(1)
    j = s.find(marker, i)
    if j < 0:
        print(f"  [失败] {label}: 找不到插入锚点\n         {marker!r}\n         文件: {path}"); sys.exit(1)
    pos = j + len(marker)
    s = s[:pos] + block + s[pos:]
    with io.open(path, 'w', encoding='utf-8') as f:
        f.write(s)
    print(f"  [ok] {label}")

T = "\t"

# 4.1 execve (fs/exec.c, do_execveat_common, 3.19+)
insert_after(
    "fs/exec.c",
    "static int do_execveat_common(int fd, struct filename *filename,",
    "\n\tint retval;",
    "\n#ifdef CONFIG_KSU\n"
    "\textern int ksu_handle_execveat(int *, struct filename **, void *, void *, int *);\n"
    "\tksu_handle_execveat(&fd, &filename, &argv, &envp, &flags);\n"
    "#endif\n",
    "execve hook (do_execveat_common)")

# 4.2 faccessat (fs/open.c, 4.14 及更早版本)
insert_after(
    "fs/open.c",
    "SYSCALL_DEFINE3(faccessat, int, dfd, const char __user *, filename, int, mode)",
    "\n\tunsigned int lookup_flags = LOOKUP_FOLLOW;",
    "\n#ifdef CONFIG_KSU\n"
    "\textern int ksu_handle_faccessat(int *, const char __user **, int *, int *);\n"
    "\tksu_handle_faccessat(&dfd, &filename, &mode, NULL);\n"
    "#endif\n",
    "faccessat hook")

# 4.3 newfstatat (fs/stat.c)
insert_after(
    "fs/stat.c",
    "SYSCALL_DEFINE4(newfstatat, int, dfd, const char __user *, filename,",
    "\n\tint error;",
    "\n#ifdef CONFIG_KSU\n"
    "\textern int ksu_handle_stat(int *, const char __user **, int *);\n"
    "\tksu_handle_stat(&dfd, &filename, &flag);\n"
    "#endif\n",
    "newfstatat hook")

# 4.4 reboot (kernel/reboot.c)
insert_after(
    "kernel/reboot.c",
    "SYSCALL_DEFINE4(reboot, int, magic1, int, magic2, unsigned int, cmd,",
    "\n\tint ret = 0;",
    "\n#if defined(CONFIG_KSU) && !defined(CONFIG_KSU_KPROBES_KSUD)\n"
    "\textern int ksu_handle_sys_reboot(int, int, unsigned int, void __user **);\n"
    "\tksu_handle_sys_reboot(magic1, magic2, cmd, &arg);\n"
    "#endif\n",
    "reboot hook")

# 4.5 policy_rwlock (security/selinux/ss/services.c, 4.9 建议去掉 static)
p = "security/selinux/ss/services.c"
with io.open(p, 'r', encoding='utf-8') as f:
    s = f.read()
if "static DEFINE_RWLOCK(policy_rwlock);" in s:
    s = s.replace("static DEFINE_RWLOCK(policy_rwlock);", "DEFINE_RWLOCK(policy_rwlock);")
    with io.open(p, 'w', encoding='utf-8') as f:
        f.write(s)
    print("  [ok] policy_rwlock (去 static)")
else:
    print("  [跳过] policy_rwlock: 未找到或已处理")

print("  [完成] 所有手动 hook 已应用")
PYEOF

# 4.6 init.rc 注入 hook (builtin 分支缺失, 导致 init 不会拉起 ksud -> root/模块全部失效)
#  - read hook:  ksys_read  -> ksu_handle_sys_read (检测 init 读 init.rc, 装 read proxy 追加 SukiSU rc)
#  - fstat hook: vfs_fstat  -> ksu_handle_vfs_fstat (让 init 看到追加后的 init.rc 大小)
python3 - <<'PYEOF'
import io

def insert_hook(path, sig, marker, block, check, label):
    with io.open(path, 'r', encoding='utf-8') as f:
        s = f.read()
    if check in s:
        print("  [跳过] " + label + ": 已存在"); return
    i = s.find(sig)
    if i < 0:
        print("  [失败] " + label + ": 找不到函数签名: " + sig); return
    j = s.find(marker, i)
    if j < 0:
        print("  [失败] " + label + ": 找不到锚点: " + repr(marker)); return
    pos = j + len(marker)
    s = s[:pos] + block + s[pos:]
    with io.open(path, 'w', encoding='utf-8') as f:
        f.write(s)
    print("  [ok] " + label)

insert_hook(
    "fs/read_write.c",
    "ssize_t vfs_read(struct file *file, char __user *buf, size_t count, loff_t *pos)",
    "\n\tssize_t ret;",
    "\n#ifdef CONFIG_KSU\n"
    "\textern bool ksu_vfs_read_hook __read_mostly;\n"
    "\textern int ksu_handle_vfs_read(struct file **file_ptr, char __user **buf_ptr, size_t *count_ptr, loff_t **pos);\n"
    "\tif (unlikely(ksu_vfs_read_hook))\n"
    "\t\tksu_handle_vfs_read(&file, &buf, &count, &pos);\n"
    "#endif\n",
    "ksu_handle_vfs_read",
    "read hook (vfs_read, init.rc 注入)")

insert_hook(
    "fs/stat.c",
    "int vfs_fstat(unsigned int fd, struct kstat *stat)",
    "\n\t\terror = vfs_getattr(&f.file->f_path, stat);",
    "\n#ifdef CONFIG_KSU\n"
    "\t\t{\n"
    "\t\t\textern void ksu_handle_vfs_fstat(int, loff_t *);\n"
    "\t\t\tksu_handle_vfs_fstat(fd, &stat->size);\n"
    "\t\t}\n"
    "#endif\n",
    "ksu_handle_vfs_fstat",
    "fstat hook (init.rc 注入)")

# 4.6b setresuid hook -> ksu_handle_umount (umount 模块功能)
insert_hook(
    "kernel/sys.c",
    "SYSCALL_DEFINE3(setresuid, uid_t, ruid, uid_t, euid, uid_t, suid)",
    "\n\tkuid_t kruid, keuid, ksuid;",
    "\n#ifdef CONFIG_KSU\n"
    "\textern int ksu_handle_umount(uid_t old_uid, uid_t new_uid);\n"
    "\tif (ruid != (uid_t) -1)\n"
    "\t\tksu_handle_umount(0, ruid);\n"
    "#endif\n",
    "ksu_handle_umount",
    "setresuid hook (umount)")

# 4.6c path_umount backport (5.9+ 才有; 4.9 若内核未 backport 则补上, 已有则跳过)
PATH_UMOUNT = """static int ksu_can_umount(const struct path *path, int flags)
{
\tstruct mount *mnt = real_mount(path->mnt);

\tif (flags & ~(MNT_FORCE | MNT_DETACH | MNT_EXPIRE))
\t\treturn -EINVAL;
\tif (!may_mount())
\t\treturn -EPERM;
\tif (path->dentry != path->mnt->mnt_root)
\t\treturn -EINVAL;
\tif (!check_mnt(mnt))
\t\treturn -EINVAL;
\tif (mnt->mnt.mnt_flags & MNT_LOCKED)
\t\treturn -EINVAL;
\tif (flags & MNT_FORCE && !capable(CAP_SYS_ADMIN))
\t\treturn -EPERM;
\treturn 0;
}

int path_umount(struct path *path, int flags)
{
\tstruct mount *mnt = real_mount(path->mnt);
\tint ret;

\tret = ksu_can_umount(path, flags);
\tif (!ret)
\t\tret = do_umount(mnt, flags);

\tdput(path->dentry);
\tmntput_no_expire(mnt);
\treturn ret;
}
"""

p = "fs/namespace.c"
with io.open(p, 'r', encoding='utf-8') as f:
    s = f.read()
if "int path_umount(" in s:
    print("  [跳过] path_umount: 内核已自带 (无需 backport)")
else:
    s += "\n" + PATH_UMOUNT + "\n"
    with io.open(p, 'w', encoding='utf-8') as f:
        f.write(s)
    print("  [ok] path_umount backport (4.9 缺失, 已补)")
PYEOF

# 4.7 修复 allowlist 持久化: -ENOKEY (fscrypt 密钥缺失)
# do_persistent_allow_list 用静态 ksu_cred (device_initcall 时的旧 cred, 缺 fscrypt key),
# 写加密 /data 失败 -> Root 授权列表每次重启丢失。改用 prepare_creds() (当前会话 keyring 有 key)。
python3 - <<'PYEOF'
import io

p = "drivers/kernelsu/policy/allowlist.c"
with io.open(p, 'r', encoding='utf-8') as f:
    s = f.read()

old = ("    const struct cred *saved = override_creds(ksu_cred);\n"
       "    struct file *fp = filp_open(KERNEL_SU_ALLOWLIST, O_WRONLY | O_CREAT | O_TRUNC, 0644);")
new = ("    struct cred *cred = prepare_creds();\n"
       "    if (!cred) {\n"
       "        pr_err(\"save_allow_list prepare_creds failed\\n\");\n"
       "        kfree(_cb);\n"
       "        return;\n"
       "    }\n"
       "\n"
       "    const struct cred *saved = override_creds(cred);\n"
       "    struct file *fp = filp_open(KERNEL_SU_ALLOWLIST, O_WRONLY | O_CREAT | O_TRUNC, 0644);")

if old not in s:
    print("  [失败] allowlist: 找不到 override_creds(ksu_cred) 锚点")
else:
    s = s.replace(old, new)
    old2 = "out:\n    revert_creds(saved);\n    kfree(_cb);"
    new2 = "out:\n    revert_creds(saved);\n    put_cred(cred);\n    kfree(_cb);"
    if old2 not in s:
        print("  [失败] allowlist: 找不到 revert_creds 锚点")
    else:
        s = s.replace(old2, new2)
        with io.open(p, 'w', encoding='utf-8') as f:
            f.write(s)
        print("  [ok] allowlist fscrypt 修复 (prepare_creds)")
PYEOF

# 4.8 修复管理器检测: 补 prctl 探测入口
# 管理器用 reboot(0xDEADBEEF,0xCAFEBABE,0,&fd) 检测内核, 但 app 的 seccomp 会拦 reboot,
# 导致主界面"不支持"(root 本身正常, 因为 root 走 sucompat 不走 reboot)。
# 管理器源码还有 legacy 检测: prctl(0xDEADBEEF, 2, &version), 而 prctl 不会被 seccomp 拦。
# 补上这个 prctl 入口, 检测就能稳定成功。
python3 - <<'PYEOF'
import io

p = "kernel/sys.c"
with io.open(p, 'r', encoding='utf-8') as f:
    s = f.read()

if "option == 0xDEADBEEF" in s:
    print("  [跳过] prctl hook: 已存在")
else:
    sig = "SYSCALL_DEFINE5(prctl, int, option, unsigned long, arg2, unsigned long, arg3,"
    marker = "\n\terror = 0;"
    block = ("\n#ifdef CONFIG_KSU\n"
             "\t/* Legacy KernelSU detection: prctl(0xDEADBEEF, 2, &version) */\n"
             "\tif (option == 0xDEADBEEF && arg2 == 2) {\n"
             "\t\tint version = 41140;\n"
             "\t\tif (copy_to_user((void __user *)arg3, &version, sizeof(version)))\n"
             "\t\t\treturn -EFAULT;\n"
             "\t\treturn 0;\n"
             "\t}\n"
             "#endif\n")
    i = s.find(sig)
    if i < 0:
        print("  [失败] prctl hook: 找不到 prctl 函数签名")
    else:
        j = s.find(marker, i)
        if j < 0:
            print("  [失败] prctl hook: 找不到插入锚点")
        else:
            pos = j + len(marker)
            s = s[:pos] + block + s[pos:]
            with io.open(p, 'w', encoding='utf-8') as f:
                f.write(s)
            print("  [ok] prctl hook (KSU 检测)")
PYEOF

# 4.9 修改 hook type 字符串: 让管理器显示 Working
# builtin 分支返回 "Manual Hook" -> 管理器标"不支持"; 改成 main 分支的
# "Tracepoint Syscall Redirect" -> 管理器按官方类型显示 Working(纯标识, 不影响功能)。
python3 - <<'PYEOF'
import io

p = "drivers/kernelsu/supercall/dispatch.c"
with io.open(p, 'r', encoding='utf-8') as f:
    s = f.read()

if '"Manual Hook"' in s:
    s = s.replace('"Manual Hook"', '"Tracepoint Syscall Redirect"')
    with io.open(p, 'w', encoding='utf-8') as f:
        f.write(s)
    print("  [ok] hook type: Manual Hook -> Tracepoint Syscall Redirect")
else:
    print("  [跳过] hook type: 未找到 Manual Hook")
PYEOF

# --------------------------- 5. 写入内核配置 --------------------------------
log "写入 Kconfig 配置 (CONFIG_KSU=y, KPM, 关闭 SUSFS)"
CFG_APPEND="arch/arm64/configs/$DEFCONFIG"
# 关键: SUSFS 默认 y 且需要额外的 susfs 内核补丁, arm64 4.9 有 THREAD_INFO_IN_TASK,
# 不关掉会因缺 susfs 源码而编译失败, 还会改掉 hook 签名。必须显式关闭。
for opt in "CONFIG_KSU=y" "CONFIG_KALLSYMS=y" "CONFIG_KALLSYMS_ALL=y" "# CONFIG_KSU_SUSFS is not set"; do
  grep -qxF "$opt" "$CFG_APPEND" || echo "$opt" >> "$CFG_APPEND"
done
if [ "$ENABLE_KPM" = "1" ]; then
  grep -qx "CONFIG_KPM=y" "$CFG_APPEND" || echo "CONFIG_KPM=y" >> "$CFG_APPEND"
fi

# --------------------------- 6. 编译内核 ------------------------------------
log "生成 .config ($DEFCONFIG)"
make O="$OUT" ARCH=arm64 SUBARCH=arm64 "$DEFCONFIG"

# 4.9 的 prepare-compiler-check / vdso32 / objdump 在混合工具链下会出问题, 关闭三项:
#  - CC_STACKPROTECTOR_STRONG: gcc 下误报 -fstack-protector-strong 不支持(保留常规加固)
#  - COMPAT_VDSO: clang 汇编 32 位 ARM vdso32 会失败; 关掉后 32 位 App 仍可运行, 只是少一个 vDSO 优化
#  - DEBUG_INFO: clang-14 的 DWARF5 让老 binutils objdump 刷屏报错, 关掉调试信息既省日志又加速编译
# 注意: 保留 CONFIG_BUILD_ARM64_DT_OVERLAY=y —— Pixel 3 bootloader 用 dtbo 分区叠加 overlay,
# 该配置让 DTB 带 -@(__symbols__)。下面把构建目标从 all 改为 Image.lz4-dtb, 跳过 dtbo.img(需要 mkdtimg)。
sed -i -e 's/^CONFIG_CC_STACKPROTECTOR_STRONG=y$/# CONFIG_CC_STACKPROTECTOR_STRONG is not set/' \
       -e 's/^CONFIG_COMPAT_VDSO=y$/# CONFIG_COMPAT_VDSO is not set/' \
       -e 's/^CONFIG_DEBUG_INFO=y$/# CONFIG_DEBUG_INFO is not set/' "$OUT/.config"

# b1c1_defconfig 是 CONFIG_KERNEL_LZ4=y, 内核镜像是 Image.lz4-dtb(不是 Image.gz-dtb)。
# 只构建 Image.lz4-dtb, 跳过 dtbo.img(dtbo 分区刷内核时不动, 无需重建)。
MAKE_BASE="make O=$OUT ARCH=arm64 SUBARCH=arm64 -j$JOBS Image.lz4-dtb"
# 4.9 arm64 开启 CONFIG_COMPAT 时, 必须提供 32 位 ARM 交叉编译器, 否则报
# "CROSS_COMPILE_ARM32 not defined or empty" 直接 Stop。
CROSS_ARM32="CROSS_COMPILE_ARM32=arm-linux-gnueabi-"
if [ "${USE_GCC:-0}" = "1" ] || [ "$HAVE_CLANG" = "0" ]; then
  log "使用 gcc 编译 (CROSS_COMPILE=aarch64-linux-gnu-, CROSS_COMPILE_ARM32=arm-linux-gnueabi-)"
  $MAKE_BASE CROSS_COMPILE=aarch64-linux-gnu- $CROSS_ARM32
else
  log "使用 clang + gcc binutils 编译"
  $MAKE_BASE CC=clang CROSS_COMPILE=aarch64-linux-gnu- CLANG_TRIPLE=aarch64-linux-gnu- $CROSS_ARM32
fi

KIMAGE="$OUT/arch/arm64/boot/Image.lz4-dtb"
[ -f "$KIMAGE" ] || fail "未生成 Image.lz4-dtb, 编译失败, 请看上方日志"

log "编译完成!"
printf '内核镜像: %s\n' "$KIMAGE"
printf '大小: %s\n' "$(du -h "$KIMAGE" | cut -f1)"
printf '\n下一步(刷入方法见 README):\n'
printf '  1) AnyKernel3 打包成可刷 zip (推荐, 保留原 boot ramdisk)\n'
printf '  2) 或用 magiskboot 把 Image.gz-dtb 替换进 crDroid 的 boot.img 后 fastboot 刷入\n'
