#!/usr/bin/env bash
# Cloud Drive · 搬运脚本（在 Actions 里跑）
#
# 密文在「公开暂存区」与「私有存储库」之间搬一趟。
# 本文件里不出现任何私有库名与令牌——它们只通过环境变量注入。
set -uo pipefail

PAPI="https://api.github.com/repos/${PAGE_OWNER}/${PAGE_REPO}"
DAPI="https://api.github.com/repos/${DRIVE_REPO}"
ST="/tmp/status.json"

# --- 工具 ------------------------------------------------------------------
page() { # 操作页面所在的公开仓库，用 workflow 自带的 GITHUB_TOKEN
  curl -sS -H "Authorization: token ${GITHUB_TOKEN}" \
       -H "Accept: application/vnd.github+json" \
       -H "X-GitHub-Api-Version: 2022-11-28" "$@"
}
drive() { # 操作私有存储库，用高权限 PAT
  curl -sS -H "Authorization: token ${DRIVE_PAT}" \
       -H "Accept: application/vnd.github+json" \
       -H "X-GitHub-Api-Version: 2022-11-28" "$@"
}
page_raw() { # 拿原文，不读 base64
  curl -sS -L -H "Authorization: token ${GITHUB_TOKEN}" \
       -H "Accept: application/vnd.github.raw" "$@"
}
drive_raw() {
  curl -sS -L -H "Authorization: token ${DRIVE_PAT}" \
       -H "Accept: application/vnd.github.raw" "$@"
}
jqr() { jq -r "$@"; }

fail() { # 写失败回执并正常退出——失败要让页面看到原因，而不是让 job 红叉了事
  echo "::error::$1"
  jq -n --arg e "$1" '{ok:false,error:$e}' > "$ST"
  exit 0
}
okjson() {
  jq -n --argjson extra "$1" '({ok:true}+$extra)' > "$ST"
}
sha_of() { # 读某仓库某路径的 sha，不存在返回空
  local api="$1" path="$2"
  local r
  r=$(curl -sS -H "Authorization: token ${3}" -H "Accept: application/vnd.github+json" \
        "${api}/contents/${path}?ref=main")
  echo "$r" | jq -r 'if type=="object" and .sha then .sha else "" end'
}
put_file() { # put_file <api> <token> <path> <本地文件> <message>
  local api="$1" tok="$2" path="$3" file="$4" msg="$5"
  # 差值推：先算本地内容的 git blob sha1，和远端比一下。
  # 一样就不写 —— 白写一次就是一个 commit，仓库只增不减，攒多了会拖垮整个库。
  local local_sha old
  local_sha=$(git hash-object -- "$file" 2>/dev/null || \
              { printf 'blob %d\0' "$(stat -c%s "$file")"; cat "$file"; } | sha1sum | cut -d' ' -f1)
  old=$(curl -sS -H "Authorization: token ${tok}" -H "Accept: application/vnd.github+json" \
        "${api}/contents/${path}?ref=main" | jq -r 'if type=="object" and .sha then .sha else "" end')
  if [ "$old" = "$local_sha" ]; then
    echo "  差值跳过（内容未变）：${path}"
    SKIPPED=$((SKIPPED + 1))
    return 0
  fi
  local b64 body
  b64=$(base64 -w0 "$file")
  if [ -n "$old" ]; then
    body=$(jq -n --arg m "$msg" --arg c "$b64" --arg s "$old" '{message:$m,content:$c,sha:$s}')
  else
    body=$(jq -n --arg m "$msg" --arg c "$b64" '{message:$m,content:$c}')
  fi
  local out
  out=$(curl -sS -X PUT -H "Authorization: token ${tok}" \
        -H "Accept: application/vnd.github+json" "${api}/contents/${path}" -d "$body")
  if echo "$out" | jq -e '.content and .commit' >/dev/null 2>&1; then
    WROTE=$((WROTE + 1))
    return 0
  fi
  echo "::error::写文件失败 ${path}: $(echo "$out" | jq -r '.message // .')"
  return 1
}
SKIPPED=0; WROTE=0
del_file() { # del_file <api> <token> <path> <message>
  local api="$1" tok="$2" path="$3" msg="$4"
  local old
  old=$(curl -sS -H "Authorization: token ${tok}" -H "Accept: application/vnd.github+json" \
        "${api}/contents/${path}?ref=main" | jq -r 'if type=="object" and .sha then .sha else "" end')
  [ -z "$old" ] && return 0
  curl -sS -X DELETE -H "Authorization: token ${tok}" -H "Accept: application/vnd.github+json" \
    "${api}/contents/${path}" -d "$(jq -n --arg m "$msg" --arg s "$old" '{message:$m,sha:$s}')" >/dev/null
  return 0
}
mkdir -p /tmp/drive
echo "{}" > "$ST"

# 存储库名：Secret 里没配就用默认值。真正的机密是令牌，不是库名——
# 私有库就算被人知道名字，没有令牌一样打不开。
[ -z "${DRIVE_REPO:-}" ] && DRIVE_REPO="liuyiming2024/Cloud_file"

# --- 解析 meta -------------------------------------------------------------
NAME=""; SIZE=0; KM=""; CAT=""; KID=""; FP=""; OID=""
if [ -n "${META}" ]; then
  M=$(echo "${META}" | base64 -d 2>/dev/null || echo '{}')
  NAME=$(echo "$M" | jq -r '.name // ""')
  SIZE=$(echo "$M" | jq -r '.size // 0')
  KM=$(echo "$M"   | jq -r '.km // "simple"')   # 这个文件用的是哪种口令模式
  CAT=$(echo "$M"  | jq -r '.cat // ""')        # 账号创建时间（bind 用）
  KID=$(echo "$M"  | jq -r '.kid // ""')        # 文件是用哪把口令加密的（存编号，不存口令）
  FP=$(echo "$M"   | jq -r '.fp // ""')         # 内容指纹，防重用
  OID=$(echo "$M"  | jq -r '.oid // ""')        # 归属：登录账号的 uid，或匿名 uid
fi

# --- 归属与站长 -------------------------------------------------------------
# 文件按归属分目录存：files/<oid>/<id>.bin
# oid 只用于分目录，不是权限凭据 —— 真正的权限在下面这条链上。
#
# 站长判定用 github.actor：谁触发的 workflow，actor 就是谁。
# 这是**不可伪造**的 —— 想让 actor 等于站长，就得有站长本人的 token，
# 而那东西只在站长自己手里。相比之下，让页面传"我是站长"这种标记毫无意义：
# 任何人都能传。所以这里只认 actor，不认页面说了什么。
# 访客配额。站长不限。
#
# 为什么这里也要限：配额不能只做在 Worker 里。
# 两条通道通向同一个仓库，只限一条等于没限 ——
# 绕过 Worker 直接走 Actions，配额就形同虚设。
# 数字必须和 worker/drive.js 里的一致。
GUEST_FILE_MAX=$((100 * 1024 * 1024))
GUEST_TOTAL_MAX=$((1024 * 1024 * 1024))

# 匿名空间存活期：半个月（15 天）没访问就清掉。
# 必须与 worker/drive.js 的 ANON_TTL_DAYS 一致 —— 两条通道写同一个索引，
# 只在一边清，另一边就会把"已经删掉"的文件重新列给人看。
ANON_TTL_DAYS=15
PURGED_N=0

OWNER_LOGIN="${DRIVE_OWNER_LOGIN:-liuyiming2024}"
IS_OWNER="false"
[ "${ACTOR:-}" = "${OWNER_LOGIN}" ] && IS_OWNER="true"

# oid 必须看起来像个 id：只允许字母数字和 - _，挡住 ../ 这类路径穿越
sanitize_oid() {
  echo "$1" | grep -Eq '^[A-Za-z0-9_-]{1,64}$' && echo "$1" || echo ""
}
OID=$(sanitize_oid "$OID")
[ -z "$OID" ] && fail "缺少或不合法的归属标识（oid）"
asset_name() { echo "${OID}__${ID}.bin"; }
store_path() { echo "files/${OID}/${ID}.bin"; }

# --- 索引读写（索引在私有库；文件名是密文，放哪都不泄密） -----------------
read_index() {
  local r
  r=$(drive_raw "${DAPI}/contents/index.json?ref=main" 2>/dev/null)
  if [ -z "$r" ] || ! echo "$r" | jq -e . >/dev/null 2>&1; then
    echo '{"v":1,"files":[]}'
  else
    echo "$r" | jq -c '.'
  fi
}
write_index() {
  local idx="$1"
  put_file "${DAPI}" "${DRIVE_PAT}" "index.json" <(echo "$idx") "更新索引 ${ID:-}" \
    || fail "索引写入私有库失败"
}
write_keys() {
  local k="$1"
  put_file "${DAPI}" "${DRIVE_PAT}" "keys.json" <(echo "$k") "更新口令登记表" \
    || fail "口令登记表写入私有库失败"
}

# --- 匿名空间：最后访问与惰性清理 ---------------------------------------
# 访问只记到「天」：同一天重复列目录，索引内容不变，put_file 的差值判断
# 会跳过写，不会给私有库堆一串没意义的 commit。
# access 是空间级映射 {oid: 'YYYY-MM-DD'}；旧索引没有它时，退回用该空间
# 里最新一条文件的 at 兜底，不至于把老文件一次性误清。
del_asset() { # del_asset <资产名>；只读查，别为清理动作平白建个 Release
  local an="$1" rid aid
  rid=$(drive "${DAPI}/releases/tags/latest" | jq -r '.id // empty')
  [ -z "$rid" ] && return 0
  aid=$(drive "${DAPI}/releases/${rid}/assets" | jq -r --arg n "$an" '.[]|select(.name==$n)|.id' | head -1)
  [ -n "$aid" ] && drive -X DELETE "${DAPI}/releases/assets/${aid}" >/dev/null
  return 0
}
purge_anon() { # 结果写到固定临时文件；用文件而不是 $(...)，否则计数传不回父 shell
  local idx="$1" cut oids o f
  cut=$(date -u -d "${ANON_TTL_DAYS} days ago" +%F)
  oids=$(echo "$idx" | jq -r --arg cut "$cut" '
    . as $i |
    ([.files[]? | .oid] + ((.access // {}) | keys)) | unique | .[] |
    select(startswith("anon-")) as $o |
    ($i.access[$o] // ([ $i.files[]? | select(.oid == $o) | (.la // .at // "") ] | max // "")) as $a |
    select(($a == "") or (($a[0:10]) < $cut)) |
    $o')
  PURGED_N=0
  for o in $oids; do
    for f in $(echo "$idx" | jq -r --arg o "$o" '.files[]? | select(.oid == $o) | .id'); do
      del_file "${DAPI}" "${DRIVE_PAT}" "files/${o}/${f}.bin" "半个月未访问清理 ${f}"
      del_asset "${o}__${f}.bin"
      PURGED_N=$((PURGED_N + 1))
    done
    idx=$(echo "$idx" | jq -c --arg o "$o" '.files = [.files[]? | select(.oid != $o)] | .access = ((.access // {}) | del(.[$o]))')
  done
  echo "$idx" > /tmp/drive/purged_idx.json
  echo "$PURGED_N" > /tmp/drive/purged_n
}

# --- Release 通道（大文件） ------------------------------------------------
ensure_release() { # 固定 tag，可重复运行；返回 release id
  local rid
  rid=$(drive "${DAPI}/releases/tags/latest" | jq -r '.id // empty')
  if [ -z "$rid" ]; then
    rid=$(drive -X POST "${DAPI}/releases" \
      -d "$(jq -n '{tag_name:"latest",name:"drive",body:"Cloud Drive 大文件存储",prerelease:false}')" \
      | jq -r '.id // empty')
  fi
  echo "$rid"
}
release_asset_up() { # release_asset_up <release_id> <asset名> <文件>
  local rid="$1" an="$2" file="$3"
  local old
  old=$(drive "${DAPI}/releases/${rid}/assets" | jq -r --arg n "$an" '.[]|select(.name==$n)|.id' | head -1)
  [ -n "$old" ] && drive -X DELETE "${DAPI}/releases/assets/${old}" >/dev/null
  local out
  out=$(curl -sS -X POST -H "Authorization: token ${DRIVE_PAT}" \
        -H "Content-Type: application/octet-stream" \
        "https://uploads.github.com/repos/${DRIVE_REPO}/releases/${rid}/assets?name=${an}" \
        --data-binary @"$file")
  echo "$out" | jq -e '.id' >/dev/null 2>&1 || { echo "::error::Release 资产上传失败: $(echo "$out"|jq -r '.message//.')"; return 1; }
  return 0
}
release_asset_down() { # release_asset_down <asset名> <输出文件>
  local an="$1" out="$2"
  local aid
  aid=$(drive "${DAPI}/releases/tags/latest" | jq -r --arg n "$an" '.assets[]?|select(.name==$n)|.id' | head -1)
  if [ -z "$aid" ]; then
    aid=$(drive "${DAPI}/releases" | jq -r --arg n "$an" '.[].assets[]?|select(.name==$n)|.id' | head -1)
  fi
  [ -z "$aid" ] && return 1
  curl -sS -L -H "Authorization: token ${DRIVE_PAT}" -H "Accept: application/octet-stream" \
    "${DAPI}/releases/assets/${aid}" -o "$out"
  return 0
}

# --- 各操作 ----------------------------------------------------------------
case "$OP" in

  put)
    SRC="/tmp/drive/in.bin"
    page_raw "${PAPI}/contents/inbox/${JOB}.bin?ref=main" -o "$SRC" \
      || fail "读不到暂存文件 inbox/${JOB}.bin"
    CSIZE=$(stat -c%s "$SRC")
    [ "$CSIZE" -lt 32 ] && fail "暂存文件是空的或过小（${CSIZE} 字节），上传可能被中断"

    # 配额。站长（actor 校验过，伪造不了）不限，其余按 oid 累计。
    # 放在写存储之前 —— 都传完了才说超了，白占一次 Actions 额度。
    if [ "$IS_OWNER" != "true" ]; then
      if [ "$CSIZE" -gt "$GUEST_FILE_MAX" ]; then
        fail "单个文件最大 $((GUEST_FILE_MAX / 1024 / 1024))MB，这个有 $((CSIZE / 1024 / 1024))MB"
      fi
      USED=$(read_index | jq -r --arg o "$OID" '[.files[]?|select(.oid==$o)|.cipher//0]|add//0')
      if [ $((USED + CSIZE)) -gt "$GUEST_TOTAL_MAX" ]; then
        fail "空间不够：已用 $((USED / 1024 / 1024))MB，上限 $((GUEST_TOTAL_MAX / 1024 / 1024))MB，还差 $(((USED + CSIZE - GUEST_TOTAL_MAX) / 1024 / 1024))MB。先删掉一些。"
      fi
    fi

    STORE="git"
    if [ "$CSIZE" -gt "${BIG}" ]; then
      STORE="release"
      RID=$(ensure_release)
      [ -z "$RID" ] && fail "无法准备大文件存储位"
      # Release 资产不支持差值（只能删了重传），所以大文件不享受差值跳过
      release_asset_up "$RID" "$(asset_name)" "$SRC" || fail "大文件写入存储失败"
    else
      put_file "${DAPI}" "${DRIVE_PAT}" "$(store_path)" "$SRC" "存入 ${ID}" \
        || fail "写入存储失败"
    fi

    IDX=$(read_index)
    # 服务端再拦一道重复：指纹撞了就不写，直接回 dup。
    # 前端已经查过一次，这一道是兜底 —— 两个标签页同时传同一个文件时，
    # 前端各自都查不到对方，只有服务端看得见全貌。
    if [ -n "$FP" ]; then
      DUP=$(echo "$IDX" | jq -r --arg f "$FP" '[.files[]?|select(.fp==$f)]|length')
      if [ "$DUP" != "0" ]; then
        del_file "${PAPI}" "${GITHUB_TOKEN}" "inbox/${JOB}.bin" "清理重复上传 ${JOB}"
        okjson "$(jq -n --arg id "$(echo "$IDX" | jq -r --arg f "$FP" '.files[]?|select(.fp==$f)|.id' | head -1)" \
                '{dup:true,id:$id}')"
        exit 0
      fi
    fi
    NEW=$(echo "$IDX" | jq -c --arg id "$ID" --arg n "$NAME" --argjson s "$SIZE" \
          --argjson c "$CSIZE" --arg st "$STORE" --arg km "$KM" --arg kid "$KID" --arg fp "$FP" \
          --arg oid "$OID" --arg t "$(date -u +%FT%TZ)" \
          '.files = ([.files[]? | select(.id != $id)] + [{id:$id,name:$n,size:$s,cipher:$c,store:$st,km:$km,kid:$kid,fp:$fp,oid:$oid,at:$t}])
           | .access = ((.access // {}) + {($oid): $t[0:10]})')
    write_index "$NEW"

    del_file "${PAPI}" "${GITHUB_TOKEN}" "inbox/${JOB}.bin" "清理暂存 ${JOB}"
    okjson "$(jq -n --arg id "$ID" --argjson c "$CSIZE" --arg st "$STORE" \
            --argjson sk "$SKIPPED" '{id:$id,cipher:$c,store:$st,skipped_writes:$sk}')"
    ;;

  get)
    # 归属校验必须在取文件之前。
    #
    # 不能只拿 oid 和 id 去拼路径 —— 那两个都是调用方给的。
    # 不校验的话，知道别人 uid 就能列（list 会把 id 一次交出来）再直接下载。
    # 删除早就有这条校验（见 del），取文件不能没有。
    IDX_GET=$(read_index)
    GET_OID=$(echo "$IDX_GET" | jq -r --arg id "$ID" '.files[]?|select(.id==$id)|.oid' | head -1)
    if [ -n "$GET_OID" ] && [ "$GET_OID" != "$OID" ] && [ "$IS_OWNER" != "true" ]; then
      fail "这个文件不属于你（归属 ${GET_OID}），只有站长能处理别人的文件"
    fi
    # 取文件也算一次访问，续上半个月的存活期
    IDX_GET=$(echo "$IDX_GET" | jq -c --arg o "$OID" --arg d "$(date -u +%F)" \
              '.access = ((.access // {}) + {($o): $d})')
    write_index "$IDX_GET"

    DST="/tmp/drive/out.bin"
    if ! drive_raw "${DAPI}/contents/$(store_path)?ref=main" -o "$DST" 2>/dev/null \
       || [ ! -s "$DST" ]; then
      release_asset_down "$(asset_name)" "$DST" || fail "存储里没有这个文件：${ID}"
    fi
    CSIZE=$(stat -c%s "$DST")
    if [ "$CSIZE" -gt "${BIG}" ]; then
      # 大文件走页面仓库的公开 Release，页面可直接匿名下载直链
      PRID=$(page "${PAPI}/releases/tags/dl" | jq -r '.id // empty')
      if [ -z "$PRID" ]; then
        PRID=$(page -X POST "${PAPI}/releases" \
          -d "$(jq -n '{tag_name:"dl",name:"download",body:"临时下载位",prerelease:false}')" | jq -r '.id // empty')
      fi
      [ -z "$PRID" ] && fail "无法准备下载位"
      # 注意：这里不是函数内，不能用 local
      old_asset=$(page "${PAPI}/releases/${PRID}/assets" | jq -r --arg n "${ID}.bin" '.[]|select(.name==$n)|.id'|head -1)
      [ -n "$old_asset" ] && page -X DELETE "${PAPI}/releases/assets/${old_asset}" >/dev/null
      curl -sS -X POST -H "Authorization: token ${GITHUB_TOKEN}" \
        -H "Content-Type: application/octet-stream" \
        "https://uploads.github.com/repos/${PAGE_OWNER}/${PAGE_REPO}/releases/${PRID}/assets?name=${ID}.bin" \
        --data-binary @"$DST" >/dev/null
      okjson "$(jq -n --arg id "$ID" --argjson c "$CSIZE" \
              --arg u "https://github.com/${PAGE_OWNER}/${PAGE_REPO}/releases/download/dl/${ID}.bin" \
              '{id:$id,cipher:$c,channel:"release",url:$u}')"
    else
      put_file "${PAPI}" "${GITHUB_TOKEN}" "outbox/${JOB}.bin" "$DST" "取出 ${ID}" \
        || fail "回传暂存区失败"
      okjson "$(jq -n --arg id "$ID" --argjson c "$CSIZE" --arg p "outbox/${JOB}.bin" '{id:$id,cipher:$c,channel:"git",path:$p}')"
    fi
    ;;

  del)
    del_file "${DAPI}" "${DRIVE_PAT}" "$(store_path)" "删除 ${ID}"
    RID=$(drive "${DAPI}/releases/tags/latest" | jq -r '.id // empty')
    if [ -n "$RID" ]; then
      AID=$(drive "${DAPI}/releases/${RID}/assets" | jq -r --arg n "$(asset_name)" '.[]|select(.name==$n)|.id'|head -1)
      [ -n "$AID" ] && drive -X DELETE "${DAPI}/releases/assets/${AID}" >/dev/null
    fi
    IDX=$(read_index)
    # 删自己的随便删；删别人的必须是站长。
    # 判定用 actor，不用页面传来的 oid —— 后者谁都能填。
    TARGET_OID=$(echo "$IDX" | jq -r --arg id "$ID" '.files[]?|select(.id==$id)|.oid' | head -1)
    if [ -n "$TARGET_OID" ] && [ "$TARGET_OID" != "$OID" ] && [ "$IS_OWNER" != "true" ]; then
      fail "这个文件不属于你（归属 ${TARGET_OID}），只有站长能处理别人的文件"
    fi
    NEW=$(echo "$IDX" | jq -c --arg id "$ID" '.files = [.files[]? | select(.id != $id)]')
    write_index "$NEW"
    okjson "$(jq -n --arg id "$ID" '{id:$id}')"
    ;;

  list)
    IDX=$(read_index)
    # 惰性清理：每次有人列目录时顺带把半个月没访问的匿名空间收走。
    purge_anon "$IDX"
    IDX=$(cat /tmp/drive/purged_idx.json)
    PURGED_N=$(cat /tmp/drive/purged_n)
    # 列目录本身算一次访问（只记到天，同日不重复写）
    IDX=$(echo "$IDX" | jq -c --arg o "$OID" --arg d "$(date -u +%F)" \
          '.access = ((.access // {}) + {($o): $d})')
    write_index "$IDX"
    # 默认只看自己的；站长看全部（含所有匿名者的）。
    # 这个"全部"只同步到**公开**仓库一份供站长浏览 —— 同步过去的是密文和编号。
    # 匿名钥匙由访客本机随机生成、不上传，站长只能知道"有这么个文件"，打不开。
    if [ "$IS_OWNER" = "true" ]; then
      VIEW=$(echo "$IDX" | jq -c '.')
      SCOPE="all"
    else
      VIEW=$(echo "$IDX" | jq -c --arg o "$OID" '.files=[.files[]?|select(.oid==$o)]')
      SCOPE="mine"
    fi
    put_file "${PAPI}" "${GITHUB_TOKEN}" "index.json" <(echo "$VIEW") "同步目录（${SCOPE}）" \
      || fail "目录同步回页面仓库失败"
    okjson "$(jq -n --argjson n "$(echo "$VIEW" | jq '.files|length')" --arg s "$SCOPE" \
            --arg o "$IS_OWNER" --argjson p "$PURGED_N" '{count:$n,scope:$s,owner:$o,purged:$p}')"
    ;;

  init)
    if [ -z "$(drive "${DAPI}/contents/index.json?ref=main" | jq -r '.sha // empty')" ]; then
      write_index '{"v":1,"files":[]}'
    fi
    if [ -z "$(drive "${DAPI}/contents/keys.json?ref=main" | jq -r '.sha // empty')" ]; then
      put_file "${DAPI}" "${DRIVE_PAT}" "keys.json" <(echo '{"v":1,"keys":[]}') "建口令登记表" \
        || fail "登记表创建失败"
    fi
    okjson '{}'
    ;;

  # 读取口令登记表（只回编号，不含任何口令）
  keys)
    K=$(drive_raw "${DAPI}/contents/keys.json?ref=main" 2>/dev/null)
    if [ -z "$K" ] || ! echo "$K" | jq -e . >/dev/null 2>&1; then K='{"v":1,"keys":[]}'; fi
    put_file "${PAPI}" "${GITHUB_TOKEN}" "keys.json" <(echo "$K" | jq -c '.') "同步口令登记表" \
      || fail "登记表同步回页面仓库失败"
    okjson "$(jq -n --argjson n "$(echo "$K" | jq '.keys|length')" '{count:$n}')"
    ;;

  # 登记一个账号的口令编号。撞了就返回 collide，页面换个轮次重算。
  # 传进来的是编号（单向摘要），不是口令本身 —— 存储侧永远看不到口令。
  bind)
    KID=$(echo "$M" | jq -r '.kid // ""')
    ROUND=$(echo "$M" | jq -r '.round // 0')
    AID=$(echo "$M" | jq -r '.aid // ""')   # 账号的盲化标识，同样不存 uid 明文
    [ -z "$KID" ] && fail "bind 缺少 kid"
    [ -z "$AID" ] && fail "bind 缺少 aid"

    K=$(drive_raw "${DAPI}/contents/keys.json?ref=main" 2>/dev/null)
    if [ -z "$K" ] || ! echo "$K" | jq -e . >/dev/null 2>&1; then K='{"v":1,"keys":[]}'; fi

    # 撞没撞：看这个编号是不是已经被**别的账号**用了
    OTHER=$(echo "$K" | jq -r --arg k "$KID" --arg a "$AID" \
            '[.keys[]?|select(.kid==$k and .aid!=$a)]|length')
    if [ "$OTHER" != "0" ]; then
      okjson "$(jq -n '{collide:true}')"
    else
      # 同一个账号的**历史轮次全部保留**（不是只留最新）。
      # 手动刷新口令之后，之前用旧口令加密的文件还得打得开 ——
      # 所以那条旧记录不能删，页面要能按 round 把它重算出来。
      NEW=$(echo "$K" | jq -c --arg aid "$AID" --arg kid "$KID" --argjson r "$ROUND" \
            --arg t "$(date -u +%FT%TZ)" \
            '.keys = ([.keys[]? | select(.kid != $kid)] + [{aid:$aid,kid:$kid,round:$r,at:$t}])')
      write_keys "$NEW"
      okjson "$(jq -n --arg kid "$KID" --argjson r "$ROUND" '{collide:false,kid:$kid,round:$r}')"
    fi
    ;;

  *)
    fail "不认识的操作：${OP}"
    ;;
esac

exit 0
