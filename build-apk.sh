#!/bin/sh
# 生成两个 APK：ace（引擎 + 服务）和 luci-app-ace（界面），适配 OpenWrt 25.12+（apk-tools v3）。
# 依赖环境：go、python3、apk-tools v3（提供 `apk mkpkg`）。
set -e

cd "$(dirname "$0")"
ROOT=$(pwd)
SRC=${ACE_SRC:-$ROOT/engine}
ARCH=${ARCH:-aarch64_cortex-a55}
VER=${VER:-1.0.0}
DIST=$ROOT/dist
STAGE=$ROOT/build

# 交叉编译需要 go 工具链；默认取 PATH 里的 go，可用 GO= 覆盖。
GO=${GO:-$(command -v go 2>/dev/null || echo go)}

# 检查 apk 是否存在（不要用 apk mkpkg --help 的退出码判断，且避免双引号里的反引号被执行）。
if ! command -v apk >/dev/null 2>&1; then
	echo '错误：未找到 apk 命令。' >&2
	echo '请在 Alpine edge 容器 / OpenWrt 25.12 SDK 环境中运行本脚本。' >&2
	exit 1
fi

echo "==> 编译引擎 (linux/arm64)"
mkdir -p "$STAGE/bin"
(cd "$SRC" && GOOS=linux GOARCH=arm64 CGO_ENABLED=0 "$GO" build \
	-ldflags "-s -w -X main.version=$VER" -o "$STAGE/bin/ace-engine" .)

echo "==> 打包"
rm -rf "$DIST" "$STAGE/ace" "$STAGE/luci" "$STAGE/_meta_ace" "$STAGE/_meta_luci"
mkdir -p "$DIST" "$STAGE/ace" "$STAGE/luci"

# --- ace ---
mkdir -p "$STAGE/ace/usr/bin" "$STAGE/ace/etc/init.d" "$STAGE/ace/etc/config" \
	"$STAGE/ace/usr/share/ace"
cp "$STAGE/bin/ace-engine" "$STAGE/ace/usr/bin/ace-engine"
cp files/etc/init.d/ace "$STAGE/ace/etc/init.d/ace"
cp files/etc/config/ace "$STAGE/ace/etc/config/ace"
cp files/usr/share/ace/run.sh "$STAGE/ace/usr/share/ace/run.sh"
# 流量采样脚本（crond 每分钟调，写 /etc/ace/diag.db 的 traffic 表）
cp files/usr/bin/ace-traffic-sample.sh "$STAGE/ace/usr/bin/ace-traffic-sample.sh"

# --- luci-app-ace ---
mkdir -p "$STAGE/luci/usr/lib/lua/luci/controller" "$STAGE/luci/usr/lib/lua/luci/view/ace" \
	"$STAGE/luci/usr/share/rpcd/acl.d"
cp files/usr/lib/lua/luci/controller/ace.lua "$STAGE/luci/usr/lib/lua/luci/controller/"
cp files/usr/lib/lua/luci/view/ace/*.htm "$STAGE/luci/usr/lib/lua/luci/view/ace/"
# 缺这个 ACL，LuCI 24.10/25.12 的 CBI 页面会直接报
# 「Insufficient permissions to read UCI configuration.」，整个设置页空白。
cp files/usr/share/rpcd/acl.d/luci-app-ace.json "$STAGE/luci/usr/share/rpcd/acl.d/"

# 显式修正权限（与原 ipk 脚本一致：可执行文件 755，配置/页面 644）
chmod 755 "$STAGE/ace/usr/bin/ace-engine" \
	"$STAGE/ace/etc/init.d/ace" \
	"$STAGE/ace/usr/share/ace/run.sh" \
	"$STAGE/ace/usr/bin/ace-traffic-sample.sh"
chmod 644 "$STAGE/ace/etc/config/ace"

chmod 644 "$STAGE/luci/usr/lib/lua/luci/controller/ace.lua" \
	"$STAGE/luci/usr/lib/lua/luci/view/ace/"*.htm \
	"$STAGE/luci/usr/share/rpcd/acl.d/luci-app-ace.json"

python3 - "$ROOT" "$STAGE" "$DIST" "$ARCH" "$VER" <<'PY'
import os, sys, subprocess, hashlib

root, stage, dist, arch, ver = sys.argv[1:6]

def write_script(path, body):
    with open(path, "w") as f:
        f.write(body)
    os.chmod(path, 0o755)

def detect_info_sep():
    out = ""
    for args in (["apk", "mkpkg", "--help"], ["apk", "mkpkg", "-h"]):
        try:
            p = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            out += p.stdout or ""
        except Exception:
            pass
    low = out.lower()
    if "key:value" in low or "name:value" in low:
        return ":"
    if "key=value" in low or "name=value" in low:
        return "="
    return None

def run_mkpkg(cmd):
    p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if p.stdout:
        sys.stdout.write(p.stdout)
    if p.returncode != 0:
        raise RuntimeError("apk mkpkg failed (%d): %s" % (p.returncode, " ".join(cmd)))

def build_apk(name, version, pkgarch, depends, desc, stage_dir, scripts):
    out = os.path.join(dist, f"{name}_{version}_{pkgarch}.apk")
    detected = detect_info_sep()
    seps = [detected] if detected else [":", "="]
    if len(seps) == 1:
        seps = [seps[0], "=" if seps[0] == ":" else ":"]

    last_err = None
    for sep in seps:
        if os.path.exists(out):
            os.remove(out)
        cmd = [
            "apk", "mkpkg",
            "--output", out,
            "--files", stage_dir,
            "--info", f"name{sep}{name}",
            "--info", f"version{sep}{version}",
            "--info", f"arch{sep}{pkgarch}",
            "--info", f"description{sep}{desc}",
            "--info", f"license{sep}MIT",
        ]
        # 关键修正：depend -> depends
        for dep in depends.split():
            cmd += ["--info", f"depends{sep}{dep}"]
        for sname, spath in scripts.items():
            cmd += ["--script", f"{sname}:{spath}"]
        try:
            run_mkpkg(cmd)
            print("   ", os.path.basename(out), os.path.getsize(out), "bytes")
            return
        except RuntimeError as e:
            last_err = e
            msg = str(e)
            if ("required info field 'name'" in msg or "Invalid argument" in msg) and sep != seps[-1]:
                continue
            raise
    if last_err:
        raise last_err

postinst = """#!/bin/sh
[ -x /usr/bin/ace-engine ] || chmod 755 /usr/bin/ace-engine
[ -x /etc/init.d/ace ] || chmod 755 /etc/init.d/ace
[ -x /usr/share/ace/run.sh ] || chmod 755 /usr/share/ace/run.sh
mkdir -p /etc/ace
# 旧版 xehn → ace 一次性迁移：搬配置、搬数据目录、清旧防火墙 zone。
OLD_CONF=/etc/config/xehn
[ -f /etc/config/xehn ] || OLD_CONF=/tmp/xehn-migrate.conf
ACE_DEFAULT_MD5=""
if [ -f "$OLD_CONF" ]; then
	CURRENT_MD5=$(md5sum /etc/config/ace 2>/dev/null | awk '{print $1}')
	if [ -f /etc/config/ace ] && [ -n "$ACE_DEFAULT_MD5" ] && [ "$CURRENT_MD5" != "$ACE_DEFAULT_MD5" ]; then
		logger -t ace "检测到用户已修改 ace 配置，跳过旧版 xehn 迁移"
	else
	/etc/init.d/xehn stop >/dev/null 2>&1
	/etc/init.d/xehn disable >/dev/null 2>&1
	cp "$OLD_CONF" /etc/config/ace
	[ -d /etc/xehn ] && cp -r /etc/xehn/. /etc/ace/ 2>/dev/null
	if uci -q get firewall.xehn >/dev/null 2>&1; then
		uci -q delete firewall.xehn
		for f in $(uci -q show firewall | sed -n "s/^\\(firewall\\.[^.]*\\)=forwarding$/\\1/p"); do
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
if [ -f /tmp/ace-config.upgrade.bak ]; then
	cp /tmp/ace-config.upgrade.bak /etc/config/ace
	rm -f /tmp/ace-config.upgrade.bak
fi
[ -x /usr/bin/mihomo ] || logger -t ace "提示：未找到 /usr/bin/mihomo，需在设置里指定内核路径"
if uci -q show ace.main >/dev/null 2>&1; then
	for kv in tun=0 lan_watchdog=1 dns_leak=1 watchdog_action=reboot; do
		k=${kv%%=*}; v=${kv#*=}
		[ -z "$(uci -q get ace.main.$k)" ] && uci -q set "ace.main.$k=$v"
	done
	uci -q commit ace
fi
ACE_VER=$(/usr/bin/ace-engine version 2>/dev/null)
[ -n "$ACE_VER" ] && uci -q set "ace.main.version=$ACE_VER" && uci -q commit ace
if [ -f /tmp/ace-was-running ]; then
	rm -f /tmp/ace-was-running
	if [ "$(uci -q get ace.main.tun)" = "1" ] || [ "$(uci -q get ace.main.enabled)" = "1" ]; then
		/etc/init.d/ace start >/dev/null 2>&1
	fi
fi
exit 0
"""

prerm = """#!/bin/sh
if ! pidof ace-engine >/dev/null 2>&1; then
	pgrep -f ace-engine >/dev/null 2>&1 || rm -f /tmp/ace-was-running
fi
: > /tmp/ace-was-running
[ -x /etc/init.d/ace ] && /etc/init.d/ace stop >/dev/null 2>&1
[ -f /etc/config/ace ] && cp /etc/config/ace /tmp/ace-config.upgrade.bak 2>/dev/null
exit 0
"""

postinst_luci = """#!/bin/sh
rm -rf /tmp/luci-indexcache /tmp/luci-modulecache 2>/dev/null
/etc/init.d/rpcd reload >/dev/null 2>&1
exit 0
"""

# 把包内默认配置的 md5 注进 postinst
with open(os.path.join(root, "files", "etc", "config", "ace"), "rb") as _f:
    _md5 = hashlib.md5(_f.read()).hexdigest()
postinst = postinst.replace('ACE_DEFAULT_MD5=""', 'ACE_DEFAULT_MD5="%s"' % _md5)

ace_meta = os.path.join(stage, "_meta_ace")
os.makedirs(ace_meta, exist_ok=True)
write_script(os.path.join(ace_meta, "postinst"), postinst)
write_script(os.path.join(ace_meta, "prerm"), prerm)

luci_meta = os.path.join(stage, "_meta_luci")
os.makedirs(luci_meta, exist_ok=True)
write_script(os.path.join(luci_meta, "postinst"), postinst_luci)

# APK 架构无关包使用 noarch
build_apk(
    "ace", ver, arch, "libc",
    "ACE WARP/AmneziaWG client engine and service",
    os.path.join(stage, "ace"),
    {
        "post-install": os.path.join(ace_meta, "postinst"),
        "post-upgrade": os.path.join(ace_meta, "postinst"),
        "pre-deinstall": os.path.join(ace_meta, "prerm"),
        "pre-upgrade": os.path.join(ace_meta, "prerm"),
    },
)

build_apk(
    "luci-app-ace", ver, "noarch", "libc ace luci-compat",
    "LuCI interface for ACE",
    os.path.join(stage, "luci"),
    {
        "post-install": os.path.join(luci_meta, "postinst"),
        "post-upgrade": os.path.join(luci_meta, "postinst"),
    },
)
PY

echo
echo "==> checksums"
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

- name: Create Release
  uses: softprops/action-gh-release@v2
  with:
    files: |
      dist/*.apk
      dist/checksums.txt
    generate_release_notes: true
