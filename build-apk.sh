#!/bin/sh
# 生成两个 apk（apk-tools v3 / ADB 格式）：ace（引擎 + 服务）和 luci-app-ace（界面）。
# 面向 OpenWrt / ImmortalWrt 25.12+（apk 包管理），不需要 OpenWrt SDK：
# 交叉编译纯 Go 引擎后，用 apk-tools >= 3.0 的 `apk mkpkg` 组装官方 ADB 容器。
#
# 用法：
#   sudo -E ./build-apk.sh                        # 默认 aarch64_cortex-a53、1.30.1
#   sudo -E env VER=1.30.1 ./build-apk.sh         # 指定版本号
#   sudo -E env APK=/path/to/apk ./build-apk.sh   # 指定 apk-tools 3 可执行文件
#
# 依赖：go（交叉编译 linux/arm64 静态引擎）、python3、apk-tools >= 3.0。
# apk mkpkg 按磁盘属主记录文件 uid/gid，所以必须 root 运行；静态 apk.static
# 不走 LD_PRELOAD，fakeroot 对它无效。
set -e

cd "$(dirname "$0")"
ROOT=$(pwd)
SRC=${ACE_SRC:-$ROOT/engine}
# YouHua PT1500-H10 2.5G 的 CPU 虽是 Cortex-A55，但 OpenONU 的 rtl9617c 目标
# 在 target/linux/rtl9617c/Makefile 中固定 CPU_TYPE:=cortex-a53，
# 因此固件 apk 仓库接受的架构标签是 aarch64_cortex-a53，不能用 a55。
ARCH=${ARCH:-aarch64_cortex-a53}
GOARCH=${GOARCH:-arm64}
VER=${VER:-1.30.1}
VER=${VER#v}
DIST=$ROOT/dist
STAGE=$ROOT/build
APK=${APK:-apk}

case "$ARCH" in
	aarch64*) ;;
	*) echo "build-apk.sh: 仅支持 aarch64（当前 ARCH=$ARCH）" >&2; exit 1 ;;
esac
if [ "$GOARCH" != "arm64" ]; then
	echo "build-apk.sh: aarch64 需要 GOARCH=arm64（当前 GOARCH=$GOARCH）" >&2
	exit 1
fi
case "$VER" in
	""|*[!0-9A-Za-z._~-]*)
		echo "build-apk.sh: 非法版本号 '$VER'（apk 要求如 1.30.1 或 1.30.1-r1）" >&2
		exit 1
		;;
esac

if [ "$(id -u)" != "0" ]; then
	echo "build-apk.sh: 需要 root 运行（例如 sudo -E ./build-apk.sh），否则包内文件属主不是 root:root" >&2
	exit 1
fi
if ! command -v "$APK" >/dev/null 2>&1 && [ ! -x "$APK" ]; then
	echo "build-apk.sh: 找不到 apk-tools 3（'$APK'）。用 APK=/path/to/apk 指定，或先安装 apk-tools-static。" >&2
	exit 1
fi
APK_VERSION=$("$APK" --version 2>/dev/null || true)
case "$APK_VERSION" in
	"apk-tools "[3-9].*) ;;
	*)
		echo "build-apk.sh: '$APK' 不是 apk-tools >= 3.0（需要 apk mkpkg）：$APK_VERSION" >&2
		exit 1
		;;
esac

GO=${GO:-$(command -v go 2>/dev/null || echo go)}

echo "==> 编译引擎 (linux/$GOARCH, 静态, 版本 $VER)"
rm -rf "$DIST" "$STAGE"
mkdir -p "$STAGE/bin" "$DIST"
(cd "$SRC" && GOOS=linux GOARCH="$GOARCH" CGO_ENABLED=0 "$GO" build \
	-ldflags "-s -w -X main.version=$VER" -o "$STAGE/bin/ace-engine" .)

echo "==> 打包 APK（$APK_VERSION）"
python3 - "$ROOT" "$STAGE" "$DIST" "$ARCH" "$VER" "$APK" <<'PY'
import hashlib
import os
import shutil
import subprocess
import sys

root, stage, dist, arch, ver, apk = sys.argv[1:7]

def write_file(path, text, mode=0o644):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="\n") as fh:
        fh.write(text)
    os.chmod(path, mode)

def install(src, dst, mode):
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    shutil.copyfile(src, dst)
    os.chmod(dst, mode)

def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()

def normalize_dirs(base):
    for dirpath, dirnames, filenames in os.walk(base):
        os.chmod(dirpath, 0o755)

def write_pkg_meta(payload, name, conffiles=()):
    """写 OpenWrt apk 的包元数据，格式与 include/package-pack.mk 一致：
    /lib/apk/packages/<pkg>.list 是包拥有的文件清单；conffiles 与
    conffiles_static 让 apk 升级时保留用户改过的配置（对应 opkg conffiles）。"""
    meta = os.path.join(payload, "lib", "apk", "packages")
    os.makedirs(meta, exist_ok=True)
    owned = []
    for dirpath, dirnames, filenames in os.walk(payload):
        dirnames.sort()
        for filename in sorted(filenames):
            full = os.path.join(dirpath, filename)
            rel = os.path.relpath(full, payload).replace(os.sep, "/")
            owned.append("/" + rel)
    owned.sort()
    write_file(os.path.join(meta, name + ".list"), "".join(p + "\n" for p in owned))
    if conffiles:
        write_file(os.path.join(meta, name + ".conffiles"),
                   "".join(c + "\n" for c in conffiles))
        lines = []
        for c in conffiles:
            full = os.path.join(payload, c.lstrip("/"))
            lines.append("%s %s\n" % (c, sha256_file(full)))
        write_file(os.path.join(meta, name + ".conffiles_static"), "".join(lines))
    os.chmod(meta, 0o755)

def build_apk(name, pkg_ver, pkg_arch, depends, desc, payload, scripts, filename):
    out = os.path.join(dist, filename)
    cmd = [
        apk, "mkpkg",
        "--info", "name:" + name,
        "--info", "version:" + pkg_ver,
        "--info", "description:" + desc,
        "--info", "arch:" + pkg_arch,
        "--info", "license:MIT",
        "--info", "origin:openwrt-ace",
        "--info", "url:https://github.com/bluepebblex-dev/openwrt-ace",
        "--info", "maintainer:ACE <dev@xhwarp.local>",
        "--info", "depends:" + depends,
        "--info", "tags:openwrt:section=net",
    ]
    for script_type, script_path in scripts.items():
        cmd += ["--script", script_type + ":" + script_path]
    cmd += ["--files", payload, "--output", out]
    env = dict(os.environ)
    env.setdefault("SOURCE_DATE_EPOCH", "0")
    subprocess.run(cmd, check=True, env=env)
    print("   ", filename, os.path.getsize(out), "bytes")

# ---------------------------------------------------------------------------
# ace：引擎、init 脚本、UCI 默认配置、流量采样脚本
# ---------------------------------------------------------------------------
ace_payload = os.path.join(stage, "ace", "files")
ace_scripts = os.path.join(stage, "ace", "scripts")

install(os.path.join(stage, "bin", "ace-engine"),
        os.path.join(ace_payload, "usr/bin/ace-engine"), 0o755)
install(os.path.join(root, "files/etc/init.d/ace"),
        os.path.join(ace_payload, "etc/init.d/ace"), 0o755)
install(os.path.join(root, "files/etc/config/ace"),
        os.path.join(ace_payload, "etc/config/ace"), 0o644)
install(os.path.join(root, "files/usr/share/ace/run.sh"),
        os.path.join(ace_payload, "usr/share/ace/run.sh"), 0o755)
# 流量采样脚本（crond 每分钟调，写 /etc/ace/diag.db 的 traffic 表）
install(os.path.join(root, "files/usr/bin/ace-traffic-sample.sh"),
        os.path.join(ace_payload, "usr/bin/ace-traffic-sample.sh"), 0o755)
normalize_dirs(ace_payload)

# ---------------------------------------------------------------------------
# luci-app-ace：控制器、页面、rpcd ACL
# ---------------------------------------------------------------------------
luci_payload = os.path.join(stage, "luci", "files")
luci_scripts = os.path.join(stage, "luci", "scripts")

install(os.path.join(root, "files/usr/lib/lua/luci/controller/ace.lua"),
        os.path.join(luci_payload, "usr/lib/lua/luci/controller/ace.lua"), 0o644)
view_dir = os.path.join(root, "files/usr/lib/lua/luci/view/ace")
for entry in sorted(os.listdir(view_dir)):
    if entry.endswith(".htm"):
        install(os.path.join(view_dir, entry),
                os.path.join(luci_payload, "usr/lib/lua/luci/view/ace", entry), 0o644)
# 缺这个 ACL，LuCI 24.10+ 的 CBI 页面会直接报
# 「Insufficient permissions to read UCI configuration.」，整个设置页空白。
install(os.path.join(root, "files/usr/share/rpcd/acl.d/luci-app-ace.json"),
        os.path.join(luci_payload, "usr/share/rpcd/acl.d/luci-app-ace.json"), 0o644)
normalize_dirs(luci_payload)

with open(os.path.join(root, "files", "etc", "config", "ace"), "rb") as _fh:
    default_md5 = hashlib.md5(_fh.read(), usedforsecurity=False).hexdigest()

# 全新安装和升级共用的幂等逻辑：迁移旧 xehn、补新增默认项、刷新版本号。
# 与 build-ipk.sh 的 postinst 等价，但 apk 升级时不会运行旧包的 prerm，
# 所以停服务/备份/重启分别放到 pre-upgrade 和 post-upgrade。
ace_common = r'''
[ -x /usr/bin/ace-engine ] || chmod 755 /usr/bin/ace-engine
[ -x /etc/init.d/ace ] || chmod 755 /etc/init.d/ace
[ -x /usr/share/ace/run.sh ] || chmod 755 /usr/share/ace/run.sh
mkdir -p /etc/ace
# 旧版 xehn → ace 一次性迁移：搬配置、搬数据目录、清旧防火墙 zone。
# 只在旧配置存在且现有 ace 配置仍是包内默认时做，避免覆盖用户改过的配置。
# opkg 时代部署脚本可能先 remove 旧包，修改过的 conffile 被改名保留，所以也认
# /tmp/xehn-migrate.conf（部署脚本提前做的快照）。
OLD_CONF=/etc/config/xehn
[ -f /etc/config/xehn ] || OLD_CONF=/tmp/xehn-migrate.conf
# 注意不能用「/etc/config/ace 不存在」做条件：安装时包内默认配置已在盘上。
# 只有现有内容与包内默认完全一致（或文件不存在）才迁移。默认配置的 md5
# 由打包脚本算好注入，升级前用户改过的配置在 post-upgrade 里已先还原。
ACE_DEFAULT_MD5="__ACE_DEFAULT_MD5__"
if [ -f "$OLD_CONF" ]; then
	CURRENT_MD5=$(md5sum /etc/config/ace 2>/dev/null | awk '{print $1}')
	if [ -f /etc/config/ace ] && [ -n "$ACE_DEFAULT_MD5" ] && [ "$CURRENT_MD5" != "$ACE_DEFAULT_MD5" ]; then
		logger -t ace "检测到用户已修改 ace 配置，跳过旧版 xehn 迁移"
	else
		/etc/init.d/xehn stop >/dev/null 2>&1
		/etc/init.d/xehn disable >/dev/null 2>&1
		cp "$OLD_CONF" /etc/config/ace
		[ -d /etc/xehn ] && cp -R /etc/xehn/. /etc/ace/ 2>/dev/null
		if uci -q get firewall.xehn >/dev/null 2>&1; then
			uci -q delete firewall.xehn
			for f in $(uci -q show firewall | sed -n "s/^\(firewall\.[^.]*\)=forwarding$/\1/p"); do
				[ "$(uci -q get $f.dest)" = "xehn" ] && uci -q delete $f
			done
			uci -q commit firewall
			/etc/init.d/firewall reload >/dev/null 2>&1
		fi
		logger -t ace "已迁移旧版 xehn 配置到 ace"
		mv /etc/config/xehn /etc/config/xehn.migrated 2>/dev/null
		rm -f /etc/rc.d/K10xehn /etc/rc.d/S99xehn
	fi
fi
rm -f /tmp/xehn-migrate.conf
# 内核不是包依赖（很多镜像里 mihomo 由 nikki 自带或手工放置），这里只提示。
[ -x /usr/bin/mihomo ] || logger -t ace "提示：未找到 /usr/bin/mihomo，需在设置里指定内核路径"
# 老版本升级上来时配置里没有新增的选项，补默认值（已有的值一律不动）。
if uci -q show ace.main >/dev/null 2>&1; then
	for kv in tun=0 lan_watchdog=1 dns_leak=1 watchdog_action=reboot; do
		k=${kv%%=*}; v=${kv#*=}
		[ -z "$(uci -q get ace.main.$k)" ] && uci -q set "ace.main.$k=$v"
	done
	uci -q commit ace
fi
# 版本号以引擎二进制为唯一事实来源，每次安装/升级刷新到 uci。
# 读已落盘的 /usr/bin/ace-engine，不硬编码 VER，避免与打进二进制的 main.version 不同步。
ACE_VER=$(/usr/bin/ace-engine version 2>/dev/null)
[ -n "$ACE_VER" ] && uci -q set "ace.main.version=$ACE_VER" && uci -q commit ace
'''.replace("__ACE_DEFAULT_MD5__", default_md5)

ace_post_install = """#!/bin/sh
# apk-tools 全新安装时运行 post-install。
# 离线刷机/镜像构建（IPKG_INSTROOT 非空）只铺文件，不碰运行态。
[ -n "${IPKG_INSTROOT:-}" ] && exit 0
# 全新安装不读取 /tmp 里可能由旧 ipk 卸载或失败升级遗留的备份/标记，
# 否则会把旧配置盖到刚装好的默认配置上，或误拉起服务。
rm -f /tmp/ace-config.upgrade.bak /tmp/ace-was-running
""" + ace_common + """
exit 0
"""

ace_pre_upgrade = r'''#!/bin/sh
# apk-tools 升级时只运行新包的 pre-upgrade / post-upgrade 脚本，
# 旧包的 pre-deinstall 不会执行，所以「记录运行状态、停服务、备份配置」都放这里。
[ -n "${IPKG_INSTROOT:-}" ] && exit 0
rm -f /tmp/ace-was-running /tmp/ace-config.upgrade.bak
# 有引擎进程即视为升级前在运行；pidof 之外补 pgrep 兜底。
if pidof ace-engine >/dev/null 2>&1 || pgrep -f ace-engine >/dev/null 2>&1; then
	: > /tmp/ace-was-running
fi
[ -x /etc/init.d/ace ] && /etc/init.d/ace stop >/dev/null 2>&1
# 先留一份用户配置；post-upgrade 还原后再做迁移/补默认项判断。
[ -f /etc/config/ace ] && cp /etc/config/ace /tmp/ace-config.upgrade.bak 2>/dev/null
exit 0
'''

ace_post_upgrade = """#!/bin/sh
# apk-tools 升级时运行新包的 post-upgrade（全新安装走 post-install）。
[ -n "${IPKG_INSTROOT:-}" ] && exit 0
# 先还原 pre-upgrade 备份的用户配置，再做迁移判断：内容与默认不同时迁移会跳过。
if [ -f /tmp/ace-config.upgrade.bak ]; then
	cp /tmp/ace-config.upgrade.bak /etc/config/ace
	rm -f /tmp/ace-config.upgrade.bak
fi
""" + ace_common + """
# 升级前服务在跑就把它拉回来。必须同步 start：后台 ( sleep 1; start ) &
# 会被 apk/opkg 的脚本会话回收，进程起不来。
if [ -f /tmp/ace-was-running ]; then
	rm -f /tmp/ace-was-running
	if [ "$(uci -q get ace.main.tun)" = "1" ] || [ "$(uci -q get ace.main.enabled)" = "1" ]; then
		/etc/init.d/ace start >/dev/null 2>&1
	fi
fi
exit 0
"""

ace_pre_deinstall = r'''#!/bin/sh
# apk-tools 卸载时运行 pre-deinstall；升级不会走这里。
[ -n "${IPKG_INSTROOT:-}" ] && exit 0
[ -x /etc/init.d/ace ] && /etc/init.d/ace stop >/dev/null 2>&1
# 卸载不备份配置：/tmp 里的残留会在下次全新安装时造成旧配置回灌。
rm -f /tmp/ace-was-running /tmp/ace-config.upgrade.bak
exit 0
'''

for script_name, script_body in (
    ("post-install", ace_post_install),
    ("post-upgrade", ace_post_upgrade),
    ("pre-upgrade", ace_pre_upgrade),
    ("pre-deinstall", ace_pre_deinstall),
):
    write_file(os.path.join(ace_scripts, script_name), script_body, 0o755)

# ---------------------------------------------------------------------------
# luci-app-ace 的维护脚本
# ---------------------------------------------------------------------------
luci_postinst = """#!/bin/sh
[ -n "${IPKG_INSTROOT:-}" ] && exit 0
rm -rf /tmp/luci-indexcache /tmp/luci-modulecache 2>/dev/null
/etc/init.d/rpcd reload >/dev/null 2>&1
exit 0
"""
write_file(os.path.join(luci_scripts, "post-install"), luci_postinst, 0o755)
write_file(os.path.join(luci_scripts, "post-upgrade"), luci_postinst, 0o755)

# --- 元数据 ---
# conffiles 让 apk 原生保留用户改过的 /etc/config/ace（对应 ipk 的 conffiles）。
write_pkg_meta(ace_payload, "ace", conffiles=("/etc/config/ace",))
write_pkg_meta(luci_payload, "luci-app-ace")

# 不写死 mihomo 依赖：ImmortalWrt 上内核常由 nikki 之类自带或手工放置，
# 写死会让整包因「依赖无解」装不上。apk 的依赖列表用空格分隔。
build_apk(
    "ace", ver, arch, "libc",
    "ACE WARP/AmneziaWG client engine and service",
    ace_payload,
    {
        "post-install": os.path.join(ace_scripts, "post-install"),
        "post-upgrade": os.path.join(ace_scripts, "post-upgrade"),
        "pre-upgrade": os.path.join(ace_scripts, "pre-upgrade"),
        "pre-deinstall": os.path.join(ace_scripts, "pre-deinstall"),
    },
    "ace_%s_%s.apk" % (ver, arch),
)
build_apk(
    "luci-app-ace", ver, "noarch", "libc ace luci-compat",
    "LuCI interface for ACE",
    luci_payload,
    {
        "post-install": os.path.join(luci_scripts, "post-install"),
        "post-upgrade": os.path.join(luci_scripts, "post-upgrade"),
    },
    "luci-app-ace_%s_noarch.apk" % ver,
)
PY

echo
echo "==> checksums"
# 发布用：只写文件名（不带 dist/ 前缀），保证下载目录里 shasum -a 256 -c 直接通过。
(cd "$DIST" && python3 - <<'PYCHK'
import glob, hashlib
lines = []
for f in sorted(glob.glob("*.apk")):
    h = hashlib.sha256(open(f, "rb").read()).hexdigest()
    lines.append("%s  %s" % (h, f))
    print("  %s  %s" % (h, f))
open("checksums.txt", "w").write("\n".join(lines) + "\n")
PYCHK
)

echo
echo "产物："
ls -la "$DIST"
