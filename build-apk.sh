#!/bin/sh
# 生成一个 apk：ace（引擎 + OpenRC 服务 + uci 兼容层）。
# apk 是「单个 gzip 压缩 tar（含 .PKGINFO、数据文件与 .post-install-rN /
# .pre-deinstall-rN 维护脚本）」，不是 ipk 的 debian-binary 三件套，
# 用 python 的 tarfile 打包能保证 uid/gid/权限干净、gzip 头确定性（mtime=0）。
#
# 与 build-ipk.sh 的差异（为什么不能照搬）：
#   - ARCH 用 Alpine 架构名（aarch64/armv7/x86_64...），不是 OpenWrt 的
#     aarch64_cortex-a53 这种「cpu 变体」命名；
#   - 不产出 luci-app-ace：Alpine 上没有 LuCI/rpcd，界面 .htm 装了也没有宿主；
#   - 服务管理：仓库里 files/etc/init.d/ace 是 procd 脚本，Alpine 用 OpenRC，
#     本脚本在打包时生成一份等效的 OpenRC 脚本替换它（拉起逻辑仍交给 run.sh）；
#   - 配置读取：run.sh 用 `uci get ace.main.xxx`，Alpine 没有 libuci，
#     随包附带 /usr/bin/uci 文本兼容层（无事务，set/delete 立即落盘）；
#   - 配置保护：apk 默认保护 /etc（用户改过的旧文件保留，包内新配置落成
#     xxx.apk-new），不需要 opkg conffiles + prerm 备份那一套。
#
# 用法（与 build-ipk.sh 一致）：
#   ARCH=aarch64 VER=1.0.0 PR=r0 sh build-apk.sh
# 环境变量：ACE_SRC / ARCH / VER / PR / GO / LICENSE / PKGURL
#
# 装机：
#   apk add --allow-untrusted ace-<VER>-<PR>.<ARCH>.apk
# 启用：
#   rc-update add ace default && rc-service ace start
set -e

cd "$(dirname "$0")"
ROOT=$(pwd)
SRC=${ACE_SRC:-$ROOT/engine}
ARCH=${ARCH:-aarch64}
VER=${VER:-1.0.0}
PR=${PR:-r0}
DIST=$ROOT/dist
STAGE=$ROOT/build-apk

# 交叉编译需要 go 工具链；默认取 PATH 里的 go，可用 GO= 覆盖。
GO=${GO:-$(command -v go 2>/dev/null || echo go)}

# Alpine 架构名 -> Go 交叉编译目标（apk 只有 arch 一个维度，没有 cpuvariant）
GOARM=
case "$ARCH" in
	aarch64) GOARCH=arm64 ;;
	armv7)   GOARCH=arm GOARM=7 ;;
	armhf)   GOARCH=arm GOARM=6 ;;
	x86_64)  GOARCH=amd64 ;;
	x86)     GOARCH=386 ;;
	ppc64le) GOARCH=ppc64le ;;
	riscv64) GOARCH=riscv64 ;;
	s390x)   GOARCH=s390x ;;
	*) echo "不支持的 Alpine 架构: $ARCH（可选 aarch64/armv7/armhf/x86_64/x86/ppc64le/riscv64/s390x）" >&2; exit 1 ;;
esac

echo "==> 编译引擎 (linux/$GOARCH, apk arch=$ARCH)"
mkdir -p "$STAGE/bin"
(cd "$SRC" && GOOS=linux GOARCH="$GOARCH" CGO_ENABLED=0 ${GOARM:+GOARM="$GOARM"} "$GO" build \
	-ldflags "-s -w -X main.version=$VER" -o "$STAGE/bin/ace-engine" .)

echo "==> 布文件"
rm -rf "$DIST" "$STAGE/ace"
mkdir -p "$STAGE/ace/usr/bin" "$STAGE/ace/usr/share/ace" \
	"$STAGE/ace/etc/init.d" "$STAGE/ace/etc/config"

cp "$STAGE/bin/ace-engine" "$STAGE/ace/usr/bin/ace-engine"
cp files/usr/share/ace/run.sh "$STAGE/ace/usr/share/ace/run.sh"
cp files/usr/bin/ace-traffic-sample.sh "$STAGE/ace/usr/bin/ace-traffic-sample.sh"
# UCI 文本原样带过去；Alpine 侧由下面的 /usr/bin/uci 兼容层解释。
cp files/etc/config/ace "$STAGE/ace/etc/config/ace"

# --- OpenRC 服务脚本（替换仓库里的 procd 版 files/etc/init.d/ace）---
cat > "$STAGE/ace/etc/init.d/ace" <<'OPENRC'
#!/sbin/openrc-run
# ACE 引擎的 Alpine/OpenRC 服务（build-apk.sh 打包时生成；仓库里
# files/etc/init.d/ace 是 procd 脚本，Alpine 上没有 procd，不能用）。
# 启动/停止逻辑仍委托给 /usr/share/ace/run.sh，uci 调用走同包附带的
# /usr/bin/uci 兼容层。若 run.sh 里另有 procd/ubus 专属调用，需要在
# 那边一并做 Alpine 适配。

description="ACE WARP/AmneziaWG client engine"
command="/bin/sh"
command_args="/usr/share/ace/run.sh"
command_background="yes"
pidfile="/run/${RC_SVCNAME}.pid"
required_files="/etc/config/ace"

depend() {
	need net
	use dns
}
OPENRC
chmod 755 "$STAGE/ace/etc/init.d/ace"

# --- uci 文本兼容层（/usr/bin/uci）---
cat > "$STAGE/ace/usr/bin/uci" <<'UCISH'
#!/bin/sh
# uci —— OpenWrt uci CLI 的最小兼容层（随 ace.apk 附带，busybox ash /
# mawk / gawk 均可运行）。
#
# 为什么要它：ace 的 run.sh 等脚本用 `uci get ace.main.tun` 读配置，
# Alpine 没有 libuci。本兼容层直接解析同样的 /etc/config/<pkg> 文本，
# 调用方不用改。
#
# 有意简化的地方：
#   - 无事务：set/delete/add_list/del_list 立即写文件，commit 为空操作；
#   - 只覆盖 ace 用到的子集：get/set/add/delete/add_list/del_list/show/commit；
#   - 段选择器支持 类型名、name、@type[N]（N 从 0 计）；
#   - 值读写都按单引号约定，带引号的值需自行转义。
# 想看别处的配置目录：UCI_CONF_DIR=/path uci ...
set -u
CONF=${UCI_CONF_DIR:-/etc/config}
QUIET=0

while [ $# -gt 0 ]; do
	case "$1" in
	-q) QUIET=1; shift ;;
	-[ADnpdf]) shift ;;
	*) break ;;
	esac
done
[ $# -ge 1 ] || { echo "uci: usage error" >&2; exit 1; }
OP=$1
KEY=${2:-}
VAL=${3:-}
Q="'"

err() {
	[ "$QUIET" = 1 ] || echo "uci: $*" >&2
	exit 1
}

case "$OP" in
commit) exit 0 ;;
get|set|add|delete|del|add_list|del_list|show) ;;
*) err "unknown command: $OP" ;;
esac

# uci 的 set 习惯把 key=value 写成一体（set ace.main.tun=1）：先把 =value 拆出来
case "$OP" in
set)
	case "$KEY" in
	*=*) VAL=${KEY#*=}; KEY=${KEY%%=*} ;;
	esac
	;;
esac
PKG=${KEY%%.*}
REST=${KEY#*.}
# `uci show <pkg>`（无 .段）时 KEY 不含点，REST 与 KEY 相同，段过滤应为空
[ "$KEY" = "$REST" ] && REST=
SEC=${REST%%.*}
OPT=""
case "$REST" in
*.*) OPT=${REST#*.} ;;
esac
if [ "$OP" = show ]; then
	[ -n "$PKG" ] || err "invalid key: $KEY"
else
	[ -n "$PKG" ] && [ -n "$SEC" ] || err "invalid key: $KEY"
fi
FILE=$CONF/$PKG
TMP=$CONF/.uci.$PKG.tmp.$$
[ -f "$FILE" ] || err "$PKG: No such file or directory"

rc=0
awk -v op="$OP" -v sec="$SEC" -v opt="$OPT" -v val="$VAL" -v q="$Q" \
	-v pk="$PKG" -v tmpf="$TMP" '
function stripq(s) { gsub(q, "", s); return s }
function valof(line) { sub(PV, "", line); return stripq(line) }
function dump(i) {
	for (i = 1; i <= NR; i++) if (L[i] != "__DEL__") print L[i] > tmpf
	close(tmpf)
}
BEGIN {
	# 全部用字符串正则：mawk/busybox awk 对「三元表达式后紧跟 /re/ 字面量」
	# 的解析有坑，字符串形式三家（gawk/mawk/busybox）都稳。
	RW = "[ \t]+"; RL = "^[ \t]+"; RR = "[ \t]+$"
	PV = "^[^ \t]+[ \t]+[^ \t]+[ \t]+"; PC = "^config([ \t]|$)"
	PA = "\\[[0-9]+\\]$"
	ANON = (substr(sec, 1, 1) == "@"); AIDX = -1; ATYPE = sec
	if (ANON) {
		t = substr(sec, 2)
		if (match(t, PA)) { AIDX = substr(t, RSTART + 1, RLENGTH - 2) + 0; ATYPE = substr(t, 1, RSTART - 1) }
		else ATYPE = t
	}
}
{ line = $0; sub(RL, "", line); sub(RR, "", line); L[NR] = line }
END {
	ncfg = 0
	for (i = 1; i <= NR; i++) if (L[i] ~ PC) { ncfg++; CB[ncfg] = i }
	G_S = 0; G_E = 0; tc = 0
	for (k = 1; k <= ncfg; k++) {
		i = CB[k]
		if (k < ncfg) j = CB[k + 1]; else j = NR + 1
		split(L[i], a, RW); ty = stripq(a[2]); nm = stripq(a[3])
		if (ANON) {
			if (ty == ATYPE) {
				tc++
				if (!G_S) {
					if (AIDX < 0 && tc == 1) { G_S = i; G_E = j }
					if (AIDX >= 0 && tc - 1 == AIDX) { G_S = i; G_E = j }
				}
			}
		}
		else if (!G_S && (ty == sec || (nm != "" && nm == sec))) { G_S = i; G_E = j }
	}

	if (op == "get") {
		if (!G_S) exit 1
		if (opt == "") { split(L[G_S], a, RW); print stripq(a[2]); exit 0 }
		found = 0; out = ""
		for (i = G_S + 1; i < G_E; i++) {
			split(L[i], a, RW)
			if ((a[1] == "option" || a[1] == "list") && a[2] == opt) {
				v = valof(L[i]); found = 1
				if (out == "") out = v; else out = out " " v
			}
		}
		if (!found) exit 1
		print out; exit 0
	}
	if (op == "show") {
		for (k = 1; k <= ncfg; k++) {
			i = CB[k]
			if (k < ncfg) j = CB[k + 1]; else j = NR + 1
			split(L[i], a, RW); ty = stripq(a[2]); nm = stripq(a[3])
			if (sec != "" && ty != sec && nm != sec) continue
			if (nm != "") sel = nm; else sel = "@" ty
			print pk "." sel "=" ty
			for (m = i + 1; m < j; m++) {
				split(L[m], b, RW)
				if (b[1] == "option" || b[1] == "list") print pk "." sel "." b[2] "=" L[m]
			}
		}
		exit 0
	}
	if (op == "add") {
		n = 0
		for (k = 1; k <= ncfg; k++) { split(L[CB[k]], a, RW); if (stripq(a[2]) == sec) n++ }
		for (i = 1; i <= NR; i++) print L[i] > tmpf
		print "" > tmpf; print "config " sec > tmpf
		close(tmpf)
		print n - 1; exit 0
	}
	if (!G_S) exit 1

	if (op == "delete" && opt == "") {
		for (i = G_S; i < G_E; i++) L[i] = "__DEL__"
		dump(); exit 0
	}
	if (op == "delete") {
		hit = 0
		for (i = G_S + 1; i < G_E; i++) {
			split(L[i], a, RW)
			if ((a[1] == "option" || a[1] == "list") && a[2] == opt) { L[i] = "__DEL__"; hit = 1 }
		}
		if (!hit) exit 1
		dump(); exit 0
	}
	if (op == "del_list") {
		hit = 0
		for (i = G_S + 1; i < G_E; i++) {
			split(L[i], a, RW)
			if (a[1] == "list" && a[2] == opt) {
				if (val == "" || valof(L[i]) == val) { L[i] = "__DEL__"; hit = 1 }
			}
		}
		if (!hit) exit 1
		dump(); exit 0
	}
	# set / add_list：先找同名行替换，没有就在段尾（最后一个非空行后）插入
	hit = 0
	if (op == "set") {
		for (i = G_S + 1; i < G_E; i++) {
			split(L[i], a, RW)
			if (a[1] == "option" && a[2] == opt) { L[i] = "\toption " opt " " q val q; hit = 1; break }
		}
	}
	if (opt == "") exit 1
	if (!hit) {
		pos = G_E - 1
		while (pos > G_S && L[pos] == "") pos--
		if (op == "add_list") NEW = "\tlist " opt " " q val q
		else NEW = "\toption " opt " " q val q
	}
	for (i = 1; i <= NR; i++) {
		if (!hit && i == pos) { print L[i] > tmpf; print NEW > tmpf; continue }
		print L[i] > tmpf
	}
	close(tmpf)
	exit 0
}
' "$FILE" || rc=1

if [ "$rc" -eq 0 ]; then
	case "$OP" in
	set|add|delete|del|add_list|del_list)
		[ -f "$TMP" ] || exit 1
		cat "$TMP" > "$FILE" && rm -f "$TMP"
		;;
	show)
		# show 输出被下游 grep -q 提前关闭管道时 awk 会以 EPIPE 退出，
		# 这不是错误，静默吞掉。
		[ -f "$TMP" ] && rm -f "$TMP"
		;;
	*)
		[ -f "$TMP" ] && rm -f "$TMP"
		;;
	esac
	exit 0
else
	[ -f "$TMP" ] && rm -f "$TMP"
	err "$OP: $KEY failed"
fi
UCISH
chmod 755 "$STAGE/ace/usr/bin/uci"

echo "==> 打包 apk"
python3 - "$ROOT" "$STAGE" "$DIST" "$ARCH" "$VER" "$PR" "${LICENSE:-}" "${PKGURL:-https://github.com/bluepebblex-dev/openwrt-ace}" <<'PY'
import os, sys, tarfile, gzip, io, time
root, stage, dist, arch, ver, pr, license_, url = sys.argv[1:9]
pkgname = "ace"
pkgver = "%s-%s" % (ver, pr)
pkgdir = os.path.join(stage, "ace")

# apk 维护脚本名：点号开头 + 动作 + -rN 序号（N 是执行顺序，一般 r0）。
post_install = """#!/bin/sh
# apk post-install（相当于 ipk 的 postinst）。
# 与 Alpine 惯例一致：不自动 enable 服务，是否开机自启交给
# rc-update add ace default；这里只做权限兜底、建数据目录、
# 把流量采样登记进 busybox crond（对应 OpenWrt 侧 crond 的用法）。
chmod 755 /usr/bin/ace-engine /usr/bin/uci /usr/bin/ace-traffic-sample.sh \\
	/usr/share/ace/run.sh /etc/init.d/ace 2>/dev/null || true
mkdir -p /etc/ace
# 内核与 OpenWrt 侧同理不做硬依赖（常由手工放置），只提示
[ -x /usr/bin/mihomo ] || echo "ACE 提示：未找到 /usr/bin/mihomo，需在配置里指定内核路径" >&2
# 流量采样（写 /etc/ace/diag.db 的 traffic 表），依赖 sqlite 包提供的 sqlite3
if [ -x /usr/bin/ace-traffic-sample.sh ] && [ -d /etc/crontabs ]; then
	if ! grep -q ace-traffic-sample /etc/crontabs/root 2>/dev/null; then
		echo "* * * * * /usr/bin/ace-traffic-sample.sh >/dev/null 2>&1" >> /etc/crontabs/root
		crontab /etc/crontabs/root 2>/dev/null
	fi
fi
# 版本号以引擎二进制为唯一事实来源，装完刷新进配置供界面读取
if [ -x /usr/bin/ace-engine ] && [ -f /etc/config/ace ]; then
	ACE_VER=$(/usr/bin/ace-engine version 2>/dev/null)
	[ -n "$ACE_VER" ] && /usr/bin/uci -q set "ace.main.version=$ACE_VER"
fi
exit 0
"""

pre_deinstall = """#!/bin/sh
# apk pre-deinstall（相当于 ipk 的 prerm）：停服务、摘掉 cron 采样行。
# /etc 下用户改过的配置由 apk 的 etc 保护机制处理，不用手工备份。
[ -x /etc/init.d/ace ] && /etc/init.d/ace stop >/dev/null 2>&1
if [ -f /etc/crontabs/root ]; then
	grep -v ace-traffic-sample /etc/crontabs/root > /tmp/ace-cron.new 2>/dev/null \\
		&& cat /tmp/ace-cron.new > /etc/crontabs/root && rm -f /tmp/ace-cron.new
	crontab /etc/crontabs/root 2>/dev/null
fi
exit 0
"""

def tar_bytes(s):
	# 中文注释是多字节，size 必须按 encode 后的字节数算，
	# 否则 tarfile 会按「字符数」截断内容（真机 apk 直接损坏）。
	return s.encode("utf-8")

post_install_b = tar_bytes(post_install)
pre_deinstall_b = tar_bytes(pre_deinstall)

# 收集文件与目录；apk 里路径不带 ./ 前缀（abuild 也是这么打的）
size = 0
rows = []  # (name, data, mode, isdir)
for dirpath, dirnames, filenames in os.walk(pkgdir):
	for d in sorted(dirnames):
		full = os.path.join(dirpath, d)
		rel = os.path.relpath(full, pkgdir).replace(os.sep, "/")
		rows.append((rel, None, 0o755, True))
	for fn in sorted(filenames):
		full = os.path.join(dirpath, fn)
		rel = os.path.relpath(full, pkgdir).replace(os.sep, "/")
		data = open(full, "rb").read()
		if (rel.startswith("etc/init.d/") or rel.startswith("usr/bin/")
				or rel.endswith(".sh")):
			mode = 0o755
		else:
			mode = 0o644
		size += len(data)
		rows.append((rel, data, mode, False))

pkginfo_lines = [
	"#Generated by build-apk.sh",
	"pkgname = " + pkgname,
	"pkgver = " + pkgver,
	"arch = " + arch,
	"timestamp = %d" % int(time.time()),
	"pkgdesc = ACE WARP/AmneziaWG client engine and service (Alpine port)",
	"url = " + url,
]
if license_:
	pkginfo_lines.append("license = " + license_)
# sqlite: ace-traffic-sample.sh 要用 sqlite3 命令行
# 不写死 mihomo 依赖：与 build-ipk.sh 同理，内核常由 nikki 之类自带或手工放置，
# Alpine 仓库里也未必有这个包名，写上会让整包因「依赖无解」装不上。
pkginfo_lines += [
	"depend = sqlite",
	"provides = %s=%s" % (pkgname, pkgver),
	"size = %d" % size,
]
pkginfo = ("\n".join(pkginfo_lines) + "\n").encode("utf-8")

def mkinfo(name, mode, length, isdir, mtime):
	ti = tarfile.TarInfo(name)
	ti.size = 0 if isdir else length
	ti.mtime = mtime
	ti.mode = mode
	ti.type = tarfile.DIRTYPE if isdir else tarfile.REGTYPE
	ti.uid = ti.gid = 0
	ti.uname = ti.gname = "root"
	return ti

out = os.path.join(dist, "%s-%s.%s.apk" % (pkgname, pkgver, arch))
os.makedirs(dist, exist_ok=True)
mtime = int(time.time())
raw = open(out, "wb")
gz = gzip.GzipFile(filename="", mode="wb", fileobj=raw, compresslevel=9, mtime=0)
with tarfile.open(fileobj=gz, mode="w", format=tarfile.GNU_FORMAT) as tf:
	tf.addfile(mkinfo(".PKGINFO", 0o644, len(pkginfo), False, mtime), io.BytesIO(pkginfo))
	tf.addfile(mkinfo(".post-install-r0", 0o755, len(post_install_b), False, mtime),
	           io.BytesIO(post_install_b))
	tf.addfile(mkinfo(".pre-deinstall-r0", 0o755, len(pre_deinstall_b), False, mtime),
	           io.BytesIO(pre_deinstall_b))
	for rel, data, mode, isdir in sorted(rows, key=lambda r: r[0]):
		tf.addfile(mkinfo(rel, mode, len(data) if data else 0, isdir, mtime),
		           None if isdir else io.BytesIO(data))
gz.close(); raw.close()
print("   ", os.path.basename(out), os.path.getsize(out), "bytes")
PY

echo
echo "==> checksums"
# 发布用：只写文件名（不带 dist/ 前缀），保证下载目录里 shasum -c 直接通过。
# 用 python3 而不是 shasum/sha256sum——两者在不同发行版上名字和选项都不一致。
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
