#!/bin/bash
# 济川AI 一键安装（macOS）：安装 OpenCode 桌面版并写好接口配置。
#
#   curl -fsSL https://cn.jichuanai.com/i/mac.sh | bash -s -- <领取号>
#
# 设计要点（DESIGN.md 第 8 节）：
#   - 全部逻辑都在函数里，最后一行才调用 main；下载到一半断了不会执行半截。
#   - 兼容 macOS 自带 bash 3.2；不依赖 python / jq / Homebrew。
#   - 读写 JSON 用系统自带的 osascript -l JavaScript（JXA）：每台 Mac 都有；能处理 null、
#     嵌套合并、保留键顺序；文件走 UTF-8 读写，不经过命令行参数，不受系统语言影响。
#     plutil 不行：它读不了含 null 的 JSON（领取接口的 password 可能是 null），也做不了合并。
#   - 不改 OpenCode.app 里的任何文件（不动签名、不动 xattr）；自动更新保持开启。
#   - 测试开关只在 JC_TEST_HOME 有值时才生效。

JC_SCRIPT_VER="1.0.0"
JC_TOTAL_STEPS=8

# ---------------------------------------------------------------- 小工具

say() { printf '%s\n' "$*"; }
step() { printf '\n[%s/%s] %s\n' "$1" "$JC_TOTAL_STEPS" "$2"; }
ok() { printf '    完成：%s\n' "$*"; }
warn() { printf '    注意：%s\n' "$*" >&2; }

# 失败：打印一行中文原因，退出码 1；EXIT 陷阱负责清理和回报。
fail() {
  JC_FAIL_MSG="$1"
  JC_FAIL_SHOWN=1
  printf '\n[失败] %s\n' "$1" >&2
  printf '       请把这一屏截图发给客服，我们会帮你处理。\n' >&2
  exit 1
}

# 只留可见字符，防止服务器返回的文本里带控制字符
clean_text() { printf '%s' "$1" | LC_ALL=C tr -d '\000-\037\177' | cut -c1-200; }

# 简单的 JSON 字符串转义（只用于我们自己拼的固定提示与阶段名）
json_str() {
  printf '%s' "$1" | LC_ALL=C sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | LC_ALL=C tr -d '\000-\037'
}

sha256_of() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | cut -d' ' -f1
  else
    openssl dgst -sha256 "$1" | sed 's/^.*= *//'
  fi
}

file_bytes() { wc -c <"$1" | tr -d ' '; }

host_of() {
  local u="${1#*://}"
  printf '%s' "${u%%/*}"
}

# 版本比较：ver_ge A B 当 A >= B（只比前四段数字）
ver_ge() {
  local a="$1" b="$2" i x y
  local IFS=.
  # shellcheck disable=SC2206
  local aa=($a) bb=($b)
  for i in 0 1 2 3; do
    x="${aa[$i]:-0}"
    y="${bb[$i]:-0}"
    x="${x//[!0-9]/}"
    y="${y//[!0-9]/}"
    x="${x:-0}"
    y="${y:-0}"
    if [ "$((10#$x))" -gt "$((10#$y))" ]; then return 0; fi
    if [ "$((10#$x))" -lt "$((10#$y))" ]; then return 1; fi
  done
  return 0
}

# ---------------------------------------------------------------- 回报（不带密钥、不带服务器文本）

# report 阶段 是否成功 [来源 字节 毫秒 提示]；尽力而为，失败一律忽略。
report() {
  [ -n "${JC_API_BASE:-}" ] || return 0
  [ -n "${JC_TARGET_JSON:-}" ] || return 0
  local stage="$1" okv="$2" src="${3:-}" bytes="${4:-0}" ms="${5:-0}" err="${6:-}"
  local body="$JC_WORK/report.json"
  printf '{%s,"stage":"%s","source":"%s","bytes":%s,"ms":%s,"ok":%s,"err":"%s"}' \
    "$JC_TARGET_JSON" "$(json_str "$stage")" "$(json_str "$src")" "$bytes" "$ms" "$okv" "$(json_str "$err")" >"$body" 2>/dev/null || return 0
  curl -sS -o /dev/null --connect-timeout 5 --max-time 10 -X POST -H 'Content-Type: application/json' \
    --data-binary "@$body" "$JC_API_BASE/api/v1/oneclick/report" >/dev/null 2>&1 || true
  return 0
}

# ---------------------------------------------------------------- 退出清理

cleanup() {
  local rc=$?
  # bash 3.2 reports a "set -u" abort to this trap with status 0; anything that did not reach the end counts as a failure
  if [ "$rc" -eq 0 ] && [ -z "${JC_DONE:-}" ]; then rc=1; fi
  trap - EXIT INT TERM HUP
  set +e
  if [ -n "${JC_MOUNTED:-}" ]; then
    hdiutil detach "$JC_MOUNTED" >/dev/null 2>&1 || hdiutil detach -force "$JC_MOUNTED" >/dev/null 2>&1
  fi
  if [ "$rc" -ne 0 ]; then
    # 拷贝到一半失败：把旧版本放回去
    if [ -n "${JC_APP_BACKUP:-}" ] && [ -e "$JC_APP_BACKUP" ] && [ -n "${JC_APP_DEST:-}" ]; then
      rm -rf "$JC_APP_DEST"
      mv "$JC_APP_BACKUP" "$JC_APP_DEST"
    fi
    if [ -z "${JC_FAIL_SHOWN:-}" ]; then
      [ -n "${JC_FAIL_MSG:-}" ] || JC_FAIL_MSG="安装中断了（${JC_STAGE:-start}）"
      printf '\n[失败] %s\n       请把这一屏截图发给客服，我们会帮你处理。\n' "$JC_FAIL_MSG" >&2
    fi
    report "${JC_STAGE:-start}" false "" 0 0 "${JC_FAIL_MSG:-}"
  fi
  case "${JC_WORK:-}" in
    */jc-oneclick.*) rm -rf "$JC_WORK" ;;
  esac
  exit "$rc"
}

on_signal() {
  JC_FAIL_MSG="安装被中断了"
  exit 130
}

# ---------------------------------------------------------------- JSON（JXA）

# 把 JXA 脚本写到工作目录。读写文件走 ObjC 桥（UTF-8），状态写进 status 文件。
write_jxa() {
  cat >"$JC_WORK/jc.js" <<'JXA_EOF'
ObjC.import('Foundation');

function readText(p) {
  var t = ObjC.unwrap($.NSString.stringWithContentsOfFileEncodingError($(p), $.NSUTF8StringEncoding, null));
  if (typeof t !== 'string') { throw new Error('unreadable'); }
  return t.replace(/^\uFEFF/, '');
}
function writeText(p, t) {
  var ok = $(t).writeToFileAtomicallyEncodingError($(p), true, $.NSUTF8StringEncoding, null);
  if (!ok) { throw new Error('unwritable'); }
}
function isObj(v) { return v !== null && typeof v === 'object' && !Array.isArray(v); }
function s(v) { return typeof v === 'string' ? v : ''; }

// 解析领取接口的回答：成功就把各字段各写成一个文件，失败就写出原因。
function parseClaim(respFile, outDir, strict) {
  var root;
  try { root = JSON.parse(readText(respFile)); } catch (e) { return 'ERR:badjson'; }
  if (!isObj(root)) { return 'ERR:badjson'; }
  if (root.code !== 0) {
    writeText(outDir + '/err_reason', s(root.reason));
    writeText(outDir + '/err_message', s(root.message));
    return 'ERRRESP';
  }
  var d = root.data;
  if (!isObj(d) || !isObj(d.account) || !isObj(d.opencode) || !isObj(d.opencode.config)) { return 'ERR:shape'; }
  if (!s(d.api_key) || !s(d.base_url) || !s(d.model) || !s(d.opencode.config.model)) { return 'ERR:shape'; }
  if (strict === 'strict' && !/^https:\/\/([a-z0-9-]+\.)*jichuanai\.com(:[0-9]+)?(\/|$)/.test(d.base_url)) { return 'ERR:baseurl'; }
  var card = isObj(d.card) ? d.card : {};
  writeText(outDir + '/api_key', d.api_key);
  writeText(outDir + '/base_url', d.base_url);
  writeText(outDir + '/model', d.model);
  writeText(outDir + '/login', s(d.account.login));
  writeText(outDir + '/password', s(d.account.password));
  writeText(outDir + '/login_url', s(d.account.login_url));
  writeText(outDir + '/spec', s(card.spec));
  writeText(outDir + '/expires_at', s(card.expires_at));
  writeText(outDir + '/oc_model', d.opencode.config.model);
  writeText(outDir + '/config.json', JSON.stringify(d.opencode.config, null, 2) + '\n');
  return 'OK';
}

// 把服务器渲染好的配置合并进已有的 opencode.json（没有就新建）。
// 只替换我们自己的服务商（jichuan）；其余键原样保留；disabled_providers 取并集。
function mergeConfig(existingFile, oursFile, outFile) {
  var result = {};
  if (existingFile !== '-') {
    var raw = readText(existingFile);
    if (raw.replace(/\s+/g, '') !== '') {
      try { result = JSON.parse(raw); } catch (e) { return 'ERR:unparseable'; }
      if (!isObj(result)) { return 'ERR:notobject'; }
    }
  }
  var ours = JSON.parse(readText(oursFile));
  if (!isObj(ours)) { return 'ERR:oursbad'; }
  Object.keys(ours).forEach(function (k) {
    var v = ours[k];
    if ((k === 'provider' || k === 'providers') && isObj(v)) {
      if (!isObj(result[k])) { result[k] = {}; }
      Object.keys(v).forEach(function (id) { result[k][id] = v[id]; });
    } else if (k === 'disabled_providers' && Array.isArray(v)) {
      var cur = Array.isArray(result[k]) ? result[k] : [];
      v.forEach(function (x) { if (cur.indexOf(x) < 0) { cur.push(x); } });
      result[k] = cur;
    } else {
      result[k] = v;
    }
  });
  // 新旧两种写法不能同时定义同一个服务商，否则会重复
  ['provider', 'providers'].forEach(function (k) {
    var other = k === 'provider' ? 'providers' : 'provider';
    if (isObj(ours[k]) && isObj(result[other])) {
      Object.keys(ours[k]).forEach(function (id) { delete result[other][id]; });
      if (Object.keys(result[other]).length === 0) { delete result[other]; }
    }
  });
  writeText(outFile, JSON.stringify(result, null, 2) + '\n');
  return 'OK';
}

function run(argv) {
  var mode = argv[0];
  var status;
  var statusFile;
  try {
    if (mode === 'claim') {
      statusFile = argv[2] + '/status';
      status = parseClaim(argv[1], argv[2], argv[3]);
    } else if (mode === 'merge') {
      statusFile = argv[4] + '/status';
      status = mergeConfig(argv[1], argv[2], argv[3]);
    } else {
      throw new Error('mode');
    }
  } catch (e) {
    status = 'ERR:' + (e && e.message ? e.message : 'exception');
  }
  if (statusFile) { writeText(statusFile, status); }
  return status;
}
JXA_EOF
}

# jxa 模式 参数...；结果看对应目录里的 status 文件
jxa() {
  osascript -l JavaScript "$JC_WORK/jc.js" "$@" >/dev/null 2>"$JC_WORK/jxa.err"
}

status_of() { cat "$1/status" 2>/dev/null || printf 'ERR:nostatus'; }

# ---------------------------------------------------------------- 第 1 步：环境

parse_target() {
  local raw="${1:-}" up
  raw="$(printf '%s' "$raw" | tr -d ' \t\r\n')"
  if [ -z "$raw" ] && [ -z "${JC_TEST_HOME:-}" ] && [ -r /dev/tty ]; then
    printf '请粘贴发货消息里的兑换码（或领取号），然后按回车：' >/dev/tty
    IFS= read -r raw </dev/tty || raw=""
    raw="$(printf '%s' "$raw" | tr -d ' \t\r\n')"
  fi
  [ -n "$raw" ] || fail "没有收到领取号。请回到下载页，重新复制整行命令再粘贴到「终端」。"
  up="$(printf '%s' "$raw" | LC_ALL=C tr '[:lower:]' '[:upper:]')"
  if printf '%s' "$up" | LC_ALL=C grep -Eq '^[0-9A-HJKMNP-TV-Z]{20}$'; then
    JC_TARGET_JSON="\"pickup\":\"$up\""
  else
    raw="$(printf '%s' "$raw" | LC_ALL=C tr '[:upper:]' '[:lower:]')"
    if printf '%s' "$raw" | LC_ALL=C grep -Eq '^[a-z0-9][a-z0-9-]{15,63}$'; then
      JC_TARGET_JSON="\"code\":\"$raw\""
    else
      fail "领取号的格式不对。请回到下载页，重新复制整行命令再粘贴。"
    fi
  fi
}

detect_env() {
  local os ver major arch_hw brand free_kb
  os="$(uname -s 2>/dev/null || true)"
  [ "$os" = "Darwin" ] || fail "这个命令只能在苹果电脑（macOS）上使用。Windows 请回到下载页下载安装程序。"

  ver="$(sw_vers -productVersion 2>/dev/null || true)"
  major="${ver%%.*}"
  case "$major" in
    '' | *[!0-9]*) warn "没读到系统版本，继续安装" ;;
    *)
      if [ "$major" -lt "$JC_MIN_MACOS" ]; then
        fail "你的系统版本是 macOS ${ver}，OpenCode 需要 macOS $JC_MIN_MACOS 或更新的系统。"
      fi
      ;;
  esac
  JC_OS_VER="$(printf '%s' "${ver:-0}" | LC_ALL=C tr -c 'A-Za-z0-9.' '_')"

  # 终端跑在 Rosetta 下时 uname -m 会说 x86_64，所以先问硬件
  arch_hw="$(sysctl -n hw.optional.arm64 2>/dev/null || true)"
  brand="$(sysctl -n machdep.cpu.brand_string 2>/dev/null || true)"
  if [ "$arch_hw" = "1" ]; then
    JC_ARCH="arm64"
  else
    case "$brand" in
      *Apple*) JC_ARCH="arm64" ;;
      *) JC_ARCH="x64" ;;
    esac
  fi
  if [ "$JC_ARCH" = "arm64" ]; then
    JC_OC_ASSET="opencode-desktop-mac-arm64.dmg"
    JC_OC_SHA="${JC_TEST_SHA_OPENCODE:-5c41827c20dbd3307bd0a1ab617d565d4ec4e9d17af5dff44a69da6dcc77ca3e}"
    JC_RG_ASSET="ripgrep-15.2.0-aarch64-apple-darwin.tar.gz"
    JC_RG_SHA="${JC_TEST_SHA_RG:-3750b2e93f37e0c692657da574d7019a101c0084da05a790c83fd335bad973e4}"
  else
    JC_OC_ASSET="opencode-desktop-mac-x64.dmg"
    JC_OC_SHA="${JC_TEST_SHA_OPENCODE:-fbaafc39a6cdd95942abcf36115596c5006160d075938601943fb0d04457f61e}"
    JC_RG_ASSET="ripgrep-15.2.0-x86_64-apple-darwin.tar.gz"
    JC_RG_SHA="${JC_TEST_SHA_RG:-af7825fcc69a2afc7a7aea55fc9af90e26421d8f20fe59df32e233c0b8a231c1}"
  fi

  free_kb="$(df -Pk "$HOME" 2>/dev/null | awk 'NR==2 {print $4}')"
  case "$free_kb" in
    '' | *[!0-9]*) warn "没读到磁盘剩余空间，继续安装" ;;
    *)
      if [ "$free_kb" -lt 1572864 ]; then
        fail "电脑剩余空间不够（需要约 1.5GB，现在约 $((free_kb / 1024))MB）。请清理一些空间后重新运行。"
      fi
      ;;
  esac
  ok "macOS ${ver:-?}，芯片 ${JC_ARCH}，空间够用"
}

# ---------------------------------------------------------------- 第 2 步：领取

# claim_one 基础地址：成功返回 0；业务拒绝返回 2（原因放进 JC_CLAIM_MSG）；
# 网络类问题返回 1（换下一个地址）
claim_one() {
  local base="$1" tries=0 http reason msg st
  local body="$JC_WORK/claim_req.json" resp="$JC_WORK/claim_resp.json" strict="strict"
  [ -z "${JC_TEST_HOME:-}" ] || strict="loose"
  printf '{%s,"nonce":"%s","client":{"os":"macos","arch":"%s","ver":"mac.sh-%s/os%s"}}' \
    "$JC_TARGET_JSON" "$JC_NONCE" "$JC_ARCH" "$JC_SCRIPT_VER" "$JC_OS_VER" >"$body"
  while [ "$tries" -lt 4 ]; do
    tries=$((tries + 1))
    http="$(curl -sS -o "$resp" -w '%{http_code}' --connect-timeout 10 --max-time 40 -X POST \
      -H 'Content-Type: application/json' --data-binary "@$body" "$base/api/v1/oneclick/claim" 2>"$JC_WORK/curl.err")" || http="000"
    rm -rf "$JC_WORK/fields"
    mkdir -p "$JC_WORK/fields"
    if [ "$http" = "000" ] || [ ! -s "$resp" ]; then return 1; fi
    jxa claim "$resp" "$JC_WORK/fields" "$strict" || true
    st="$(status_of "$JC_WORK/fields")"
    case "$st" in
      OK) return 0 ;;
      ERRRESP)
        reason="$(cat "$JC_WORK/fields/err_reason" 2>/dev/null || true)"
        msg="$(clean_text "$(cat "$JC_WORK/fields/err_message" 2>/dev/null || true)")"
        case "$reason" in
          ONECLICK_BUSY)
            if [ "$tries" -lt 4 ]; then
              sleep "$JC_RETRY_SLEEP"
              continue
            fi
            JC_CLAIM_MSG="${msg:-正在处理，请稍候重试}"
            return 2
            ;;
          ONECLICK_UNAVAILABLE) return 1 ;;
          ONECLICK_*)
            JC_CLAIM_MSG="${msg:-这张卡暂时不能一键安装，请联系客服}"
            return 2
            ;;
          *) return 1 ;; # 不是我们服务器的回答（比如网关页面），试下一个地址
        esac
        ;;
      *) return 1 ;;
    esac
  done
  return 1
}

do_claim() {
  local base rc
  for base in $JC_API_BASES; do
    base="${base%/}"
    if claim_one "$base"; then
      JC_API_BASE="$base"
      return 0
    else
      rc=$?
    fi
    if [ "$rc" -eq 2 ]; then
      fail "$JC_CLAIM_MSG"
    fi
  done
  fail "连不上济川服务器，请检查网络后重新运行；如果一直这样，请联系客服。"
}

# ---------------------------------------------------------------- 第 3 步：配置文件

backup_file() {
  local f="$1" b n=0
  b="$f._orig_$(date +%Y%m%d%H%M%S)"
  while [ -e "$b" ]; do
    n=$((n + 1))
    b="$f._orig_$(date +%Y%m%d%H%M%S)_$n"
  done
  cp -p "$f" "$b"
  chmod 600 "$b" 2>/dev/null || true
  JC_LAST_BACKUP="$b"
}

# 只保留最近 2 份备份（名字里带时间，按字母序就是时间序）
prune_backups() {
  local f="$1" n i=0 b
  set -- "$f"._orig_*
  [ -e "$1" ] || return 0
  n=$#
  for b in "$@"; do
    i=$((i + 1))
    if [ "$i" -le $((n - 2)) ]; then rm -f "$b"; fi
  done
}

write_config() {
  local dir="$HOME/.config/opencode"
  local json="$dir/opencode.json" jsonc="$dir/opencode.jsonc"
  local target="$json" existing="-" st merged="$JC_WORK/merged.json" mdir="$JC_WORK/merge"
  mkdir -p "$dir" "$mdir" || fail "没法创建配置目录（${dir}），请联系客服。"

  # 带注释的 opencode.jsonc 会盖过 .json。能当普通 JSON 读就直接合并进去；不行就备份后挪开。
  if [ -f "$jsonc" ]; then
    cp "$jsonc" "$JC_WORK/existing.json"
    jxa merge "$JC_WORK/existing.json" "$JC_WORK/fields/config.json" "$merged" "$mdir" || true
    st="$(status_of "$mdir")"
    if [ "$st" = "OK" ]; then
      target="$jsonc"
      existing="$JC_WORK/existing.json"
    else
      backup_file "$jsonc"
      rm -f "$jsonc"
      warn "你原来的 opencode.jsonc 带注释，没法自动合并；已备份为 $(basename "$JC_LAST_BACKUP")，并改用新的 opencode.json。"
    fi
  fi
  if [ "$target" = "$json" ] && [ -f "$json" ]; then
    cp "$json" "$JC_WORK/existing.json"
    existing="$JC_WORK/existing.json"
  fi

  rm -f "$mdir/status" "$merged"
  jxa merge "$existing" "$JC_WORK/fields/config.json" "$merged" "$mdir" || true
  st="$(status_of "$mdir")"
  if [ "$st" != "OK" ] && [ "$existing" != "-" ]; then
    # 现有文件不是合法 JSON：备份后用新的
    backup_file "$target"
    warn "你原来的 $(basename "$target") 不是标准格式，没法自动合并；已备份为 $(basename "$JC_LAST_BACKUP")，并写入新的配置。"
    rm -f "$mdir/status" "$merged" "$target"
    jxa merge "-" "$JC_WORK/fields/config.json" "$merged" "$mdir" || true
    st="$(status_of "$mdir")"
  fi
  [ "$st" = "OK" ] || fail "没能生成配置文件，请联系客服。"

  if [ -f "$target" ] && cmp -s "$merged" "$target"; then
    chmod 600 "$target" 2>/dev/null || true
    ok "配置文件已经是正确的（${target}）"
    return 0
  fi
  if [ -f "$target" ]; then
    backup_file "$target"
    ok "原配置已备份为 $(basename "$JC_LAST_BACKUP")"
  fi
  (
    umask 077
    cp "$merged" "$target.jc-tmp"
  ) || fail "写配置文件失败（${target}），请联系客服。"
  chmod 600 "$target.jc-tmp"
  mv "$target.jc-tmp" "$target" || fail "写配置文件失败（${target}），请联系客服。"
  prune_backups "$target"
  ok "配置已写入 $target"
}

# ---------------------------------------------------------------- 下载（多源 + 哈希 + 续传）

# fetch_verified 种类(oc|rg) 文件名 期望哈希 目标路径
# 成功时设置 JC_DL_SOURCE / JC_DL_BYTES / JC_DL_MS；失败时设置 JC_DL_REASON。
# 每个来源最多试 4 次：中途断了就接着下（-C -），文件下完了哈希不对就删掉重下一次，再不对换下一个来源。
fetch_verified() {
  local kind="$1" asset="$2" want="$3" dest="$4" dirs d url part got rc attempts before after started
  local mismatch=0
  if [ "$kind" = "oc" ]; then dirs="$JC_OC_DIRS"; else dirs="$JC_RG_DIRS"; fi
  part="$dest.part"

  # 上次已经下完且哈希对：直接复用
  if [ -f "$dest" ] && [ "$(sha256_of "$dest")" = "$want" ]; then
    JC_DL_SOURCE="cache"
    JC_DL_BYTES="$(file_bytes "$dest")"
    JC_DL_MS=0
    return 0
  fi
  rm -f "$dest"

  started=$SECONDS
  for d in $dirs; do
    url="${d%/}/$asset"
    say "    下载来源：$(host_of "$url")"
    attempts=0
    while [ "$attempts" -lt 4 ]; do
      attempts=$((attempts + 1))
      before=0
      [ ! -f "$part" ] || before="$(file_bytes "$part")"
      rc=0
      if [ -t 1 ]; then
        curl -fL -# --connect-timeout 15 --speed-limit 10240 --speed-time 60 -C - -o "$part" "$url" || rc=$?
      else
        curl -fsSL --connect-timeout 15 --speed-limit 10240 --speed-time 60 -C - -o "$part" "$url" 2>"$JC_WORK/dl.err" || rc=$?
      fi
      after=0
      [ ! -f "$part" ] || after="$(file_bytes "$part")"
      if [ "$after" -eq 0 ]; then
        rm -f "$part"
        break # 这个来源连不上或没有这个文件，换下一个
      fi
      if [ "$rc" -ne 0 ] && [ "$after" -gt "$before" ]; then
        continue # 下到一半断了，但有进展：接着下
      fi
      got="$(sha256_of "$part")"
      if [ "$got" = "$want" ]; then
        mv "$part" "$dest"
        JC_DL_SOURCE="$(host_of "$url")"
        JC_DL_BYTES="$(file_bytes "$dest")"
        JC_DL_MS=$(((SECONDS - started) * 1000))
        return 0
      fi
      # 没下完又没进展：残片留着，换来源（或下次运行）接着下
      [ "$rc" -eq 0 ] || break
      # 下完了但哈希不对：删掉。续传接错了的话在同一个来源整个重下一次，否则直接换来源。
      rm -f "$part"
      mismatch=1
      warn "下载的文件校验没通过"
      [ "$before" -gt 0 ] && [ "$rc" -eq 0 ] || break
    done
  done
  if [ "$mismatch" -eq 1 ]; then
    JC_DL_REASON="校验没通过"
  else
    JC_DL_REASON="下载失败"
  fi
  return 1
}

# ---------------------------------------------------------------- 第 4 步：ripgrep

# OpenCode 的搜索工具先找 PATH 里的 rg，再找 <缓存目录>/opencode/bin/rg，都没有才去 GitHub 下
# （国内连不上），所以提前放好。位置依据 core/src/ripgrep/binary.ts + util/src/global.ts。
place_ripgrep() {
  local bindir="${XDG_CACHE_HOME:-$HOME/.cache}/opencode/bin" target ver_out arc="$JC_DL_DIR/$JC_RG_ASSET" extracted
  JC_DL_SOURCE=""
  JC_DL_BYTES=0
  JC_DL_MS=0
  target="$bindir/rg"
  if [ -x "$target" ]; then
    ver_out="$("$target" --version 2>/dev/null || true)"
    case "$ver_out" in
      *"ripgrep 15."*)
        ok "搜索工具已经就位（${target}）"
        return 0
        ;;
    esac
  fi
  if ! fetch_verified rg "$JC_RG_ASSET" "$JC_RG_SHA" "$arc"; then
    fail "搜索工具（ripgrep）${JC_DL_REASON}。请检查网络后重新运行。"
  fi
  mkdir -p "$JC_WORK/rg" "$bindir" || fail "没法创建目录 ${bindir}，请联系客服。"
  tar -xzf "$arc" -C "$JC_WORK/rg" || fail "搜索工具解压失败，请重新运行。"
  extracted="$JC_WORK/rg/${JC_RG_ASSET%.tar.gz}/rg"
  [ -f "$extracted" ] || fail "搜索工具的安装包内容不对，请联系客服。"
  cp "$extracted" "$target.jc-tmp" || fail "写入搜索工具失败（${target}），请联系客服。"
  chmod 755 "$target.jc-tmp"
  mv "$target.jc-tmp" "$target"
  rm -f "$arc"
  ok "搜索工具已放到 ${target}（来源 ${JC_DL_SOURCE}）"
}

# ---------------------------------------------------------------- 第 5 步：OpenCode 本体

pick_apps_dir() {
  local sys_apps="${JC_TEST_APPLICATIONS:-/Applications}"
  if [ -d "$sys_apps" ] && [ -w "$sys_apps" ]; then
    JC_APPS_DIR="$sys_apps"
  else
    JC_APPS_DIR="$HOME/Applications"
    mkdir -p "$JC_APPS_DIR" || fail "没法创建 ${JC_APPS_DIR}，请联系客服。"
    warn "「应用程序」文件夹没有写入权限，改装到 $JC_APPS_DIR"
  fi
  JC_APP_DEST="$JC_APPS_DIR/OpenCode.app"
}

app_version() {
  defaults read "$1/Contents/Info" CFBundleShortVersionString 2>/dev/null || true
}

# 请 OpenCode 自己退出；不按进程名强杀
quit_running_app() {
  local i=0
  pgrep -x OpenCode >/dev/null 2>&1 || return 0
  say "    OpenCode 正在运行，先请它退出…"
  osascript -e 'tell application "OpenCode" to quit' >/dev/null 2>&1 || true
  while pgrep -x OpenCode >/dev/null 2>&1; do
    i=$((i + 1))
    if [ "$i" -gt 20 ]; then
      fail "OpenCode 还在运行，没法替换。请先手动退出 OpenCode（菜单栏 OpenCode > 退出），再重新运行这条命令。"
    fi
    sleep 1
  done
}

install_app() {
  local dmg="$JC_DL_DIR/$JC_OC_ASSET" mnt="$JC_WORK/mnt" installed backup_name
  JC_DL_SOURCE=""
  JC_DL_BYTES=0
  JC_DL_MS=0
  pick_apps_dir
  installed="$(app_version "$JC_APP_DEST")"
  if [ -n "$installed" ] && [ -f "$JC_APP_DEST/Contents/Info.plist" ] && ver_ge "$installed" "$JC_OC_VERSION"; then
    ok "OpenCode $installed 已经装好了，不用重新下载（${JC_APP_DEST}）"
    JC_DL_SOURCE="installed"
    return 0
  fi

  say "    下载约 $JC_OC_SIZE_MB MB，国内网络可能需要几分钟到十几分钟，请保持联网。"
  if ! fetch_verified oc "$JC_OC_ASSET" "$JC_OC_SHA" "$dmg"; then
    fail "OpenCode 安装包${JC_DL_REASON}。请检查网络后重新运行；已下载的部分会接着用。"
  fi
  ok "下载完成（来源 ${JC_DL_SOURCE}）"
  report "download" true "$JC_DL_SOURCE" "$JC_DL_BYTES" "$JC_DL_MS" ""

  JC_STAGE="install"
  quit_running_app
  mkdir -p "$mnt"
  hdiutil attach -nobrowse -readonly -noverify -noautoopen -mountpoint "$mnt" "$dmg" >"$JC_WORK/attach.log" 2>&1 \
    || fail "打开安装包失败（hdiutil）。请重新运行；如果仍然失败请联系客服。"
  JC_MOUNTED="$mnt"
  [ -d "$mnt/OpenCode.app" ] || fail "安装包里没找到 OpenCode.app，请联系客服。"

  if [ -e "$JC_APP_DEST" ]; then
    backup_name="$JC_APPS_DIR/.OpenCode.app.jc-old-$(date +%Y%m%d%H%M%S)"
    mv "$JC_APP_DEST" "$backup_name" || fail "没法替换旧版 OpenCode（${JC_APP_DEST}），请先把它拖进废纸篓再重新运行。"
    JC_APP_BACKUP="$backup_name"
  fi
  ditto "$mnt/OpenCode.app" "$JC_APP_DEST" || fail "拷贝 OpenCode 失败（可能是空间不够或没有权限）。"
  [ -f "$JC_APP_DEST/Contents/Info.plist" ] || fail "拷贝出来的 OpenCode 不完整，请重新运行。"

  hdiutil detach "$mnt" >/dev/null 2>&1 || hdiutil detach -force "$mnt" >/dev/null 2>&1 || true
  JC_MOUNTED=""
  if [ -n "$JC_APP_BACKUP" ]; then
    rm -rf "$JC_APP_BACKUP"
    JC_APP_BACKUP=""
  fi
  rm -f "$dmg"
  ok "OpenCode 已装到 $JC_APP_DEST"
}

# ---------------------------------------------------------------- 第 6 步：账号文件

write_account_file() {
  local name="济川AI-账号信息.txt" dest tmp pw
  local api_key base_url model login login_url spec expires
  api_key="$(cat "$JC_WORK/fields/api_key")"
  base_url="$(cat "$JC_WORK/fields/base_url")"
  model="$(cat "$JC_WORK/fields/oc_model")"
  login="$(cat "$JC_WORK/fields/login")"
  login_url="$(cat "$JC_WORK/fields/login_url")"
  spec="$(cat "$JC_WORK/fields/spec")"
  expires="$(cat "$JC_WORK/fields/expires_at")"
  pw="$(cat "$JC_WORK/fields/password")"
  [ -n "$pw" ] || pw="（你已经改过密码，请用你改过的密码）"
  tmp="$JC_WORK/account.txt"
  (
    umask 077
    {
      printf '济川AI 账号信息（请自己保管，不要发给别人）\n'
      printf '================================================\n\n'
      printf '【网站账号】可以登录网站查看额度和用量\n'
      printf '  登录地址：%s\n' "$login_url"
      printf '  账号：%s\n' "$login"
      printf '  密码：%s\n\n' "$pw"
      printf '【OpenCode 已经配置好】打开软件就能用\n'
      printf '  接口地址：%s\n' "$base_url"
      printf '  密钥：%s\n' "$api_key"
      printf '  默认型号：%s\n' "$model"
      [ -z "$spec" ] || printf '  你的套餐：%s\n' "$spec"
      [ -z "$expires" ] || printf '  到期时间：%s\n' "$expires"
      printf '\n【小提示】\n'
      printf '  1. 软件是英文界面：打开 OpenCode，在设置里把语言改成简体中文。\n'
      printf '  2. 初次打开可能提示「想访问文稿文件夹」，点「好」即可，它要在里面建一个默认项目。\n'
      printf '  3. 配置文件在：%s\n' "$HOME/.config/opencode/opencode.json"
      printf '  4. 重新运行安装命令是安全的：账号和密钥不会变。\n'
    } >"$tmp"
  ) || fail "生成账号文件失败，请联系客服。"

  JC_ACCOUNT_FILE=""
  for dest in "$HOME/Desktop/$name" "$HOME/$name"; do
    if cp "$tmp" "$dest" 2>/dev/null; then
      chmod 600 "$dest" 2>/dev/null || true
      JC_ACCOUNT_FILE="$dest"
      break
    fi
  done
  [ -n "$JC_ACCOUNT_FILE" ] || fail "没法把账号信息写到桌面或家目录，请联系客服。"
  if [ "$JC_ACCOUNT_FILE" != "$HOME/Desktop/$name" ]; then
    warn "桌面没有写入权限（可能刚才点了「不允许」），账号信息改存到了你的家目录。"
  fi
  ok "账号信息已保存：$JC_ACCOUNT_FILE"
}

# ---------------------------------------------------------------- main

init_constants() {
  JC_OC_VERSION="2.4.4"
  JC_OC_SIZE_MB="350"
  JC_MIN_MACOS=12 # 按 Electron 44 的系统要求推测填写；云机核实后再改
  JC_API_BASES="https://cn.jichuanai.com https://jc.jichuanai.com"
  JC_OC_DIRS="https://dl.jichuanai.com/oneclick/opencode/v$JC_OC_VERSION https://github.com/anomalyco/opencode/releases/download/v$JC_OC_VERSION"
  JC_RG_DIRS="https://dl.jichuanai.com/oneclick/ripgrep/15.2.0 https://github.com/BurntSushi/ripgrep/releases/download/15.2.0"
  JC_RETRY_SLEEP=2
  JC_FAIL_SHOWN=""
  JC_FAIL_MSG=""
  JC_STAGE="start"
  JC_MOUNTED=""
  JC_APP_BACKUP=""
  JC_APP_DEST=""
  JC_API_BASE=""
  JC_TARGET_JSON=""
  JC_CLAIM_MSG=""
  JC_DL_REASON=""
  JC_DL_SOURCE=""
  JC_DL_BYTES=0
  JC_DL_MS=0
  JC_ACCOUNT_FILE=""
  JC_OS_VER="0"
  JC_WORK=""

  if [ -n "${JC_TEST_HOME:-}" ]; then
    # 测试模式：假的家目录；接口与镜像可以换成本机假服务器
    if [ ! -d "$JC_TEST_HOME" ]; then
      printf '[失败] JC_TEST_HOME 指向的目录不存在\n' >&2
      exit 1
    fi
    HOME="$JC_TEST_HOME"
    export HOME
    [ -z "${JC_TEST_API:-}" ] || JC_API_BASES="$JC_TEST_API"
    if [ -n "${JC_TEST_MIRRORS:-}" ]; then
      JC_OC_DIRS=""
      JC_RG_DIRS=""
      local m
      for m in $JC_TEST_MIRRORS; do
        JC_OC_DIRS="$JC_OC_DIRS ${m%/}/opencode/v$JC_OC_VERSION"
        JC_RG_DIRS="$JC_RG_DIRS ${m%/}/ripgrep/15.2.0"
      done
    fi
    JC_RETRY_SLEEP="${JC_TEST_RETRY_SLEEP:-0}"
  else
    # 没有 JC_TEST_HOME 时，任何 JC_TEST_* 变量都不认
    unset JC_TEST_API JC_TEST_MIRRORS JC_TEST_SHA_OPENCODE JC_TEST_SHA_RG JC_TEST_APPLICATIONS JC_TEST_RETRY_SLEEP
  fi
}

main() {
  set -euo pipefail
  # 最后一行写成 main "$@" --jc-end：下载被截断时不可能带着这个结尾，宁可不跑也不要半截运行
  local last="" arg1="${1:-}"
  for last in "$@"; do :; done
  if [ "$last" != "--jc-end" ]; then
    printf '[失败] 脚本没有下载完整，请重新复制整行命令再运行一次。
' >&2
    exit 1
  fi
  [ "$arg1" != "--jc-end" ] || arg1=""
  exec </dev/null
  init_constants
  trap cleanup EXIT
  trap on_signal INT TERM HUP

  local tmpbase="${TMPDIR:-/tmp}"
  JC_WORK="$(mktemp -d "${tmpbase%/}/jc-oneclick.XXXXXX")" || {
    printf '[失败] 没法创建临时目录，请联系客服。\n' >&2
    exit 1
  }
  JC_DL_DIR="$HOME/Library/Caches/jichuan-oneclick"
  mkdir -p "$JC_DL_DIR" || fail "没法创建下载目录，请联系客服。"
  JC_NONCE="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"

  say "济川AI 一键安装（macOS）"
  say "全程不需要输入开机密码，大约需要几分钟到十几分钟。"

  step 1 "检查电脑环境…"
  parse_target "$arg1"
  write_jxa
  detect_env

  step 2 "验证领取号并开通账号…"
  JC_STAGE="claim"
  do_claim
  ok "领取成功"
  report "claim" true "" 0 0 ""

  step 3 "写入 OpenCode 配置…"
  JC_STAGE="config"
  write_config
  report "config" true "" 0 0 ""

  step 4 "准备搜索工具（ripgrep）…"
  JC_STAGE="ripgrep"
  place_ripgrep
  report "ripgrep" true "$JC_DL_SOURCE" "$JC_DL_BYTES" "$JC_DL_MS" ""

  step 5 "下载并安装 OpenCode…"
  JC_STAGE="download"
  install_app
  report "install" true "$JC_DL_SOURCE" "$JC_DL_BYTES" "$JC_DL_MS" ""

  step 6 "保存账号信息…"
  JC_STAGE="account"
  write_account_file
  report "account" true "" 0 0 ""

  step 7 "打开 OpenCode…"
  JC_STAGE="launch"
  if open -a "$JC_APP_DEST" >/dev/null 2>&1; then
    ok "已打开"
  else
    warn "没能自动打开，请到「应用程序」里手动打开 OpenCode。"
  fi

  step 8 "完成"
  JC_STAGE="done"
  JC_DONE=1
  report "done" true "" 0 0 ""
  say ""
  say "装好了。OpenCode 已经打开，在输入框里直接说要做什么就行。"
  say "账号和密码在这个文件里：$JC_ACCOUNT_FILE"
  say "（如果 OpenCode 是英文界面，到设置里把语言改成简体中文。）"
}

main "$@" --jc-end
