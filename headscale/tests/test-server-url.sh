#!/usr/bin/env bash
# 伺服器 URL 留空（或是 0.1.9 以前的預設值）時用這台的主機名稱，並在 Headscale
# 建立資料庫後固定下來（rootfs/usr/lib/woow-headscale/server-url.sh）。
# 不需要 docker：用假的 bashio::log.*／bashio::exit.nok 與假的主機名稱，只要 jq。
# Usage: bash headscale/tests/test-server-url.sh
set -euo pipefail

addon_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT

bashio::log.info() { printf 'INFO %s\n' "$*" >> "${work}/log"; }
bashio::log.warning() { printf 'WARN %s\n' "$*" >> "${work}/log"; }
bashio::exit.nok() { printf 'NOK %s\n' "$*" >> "${work}/log"; exit 1; }
# shellcheck source=/dev/null
source "${addon_dir}/rootfs/usr/lib/woow-headscale/server-url.sh"
# 主機名稱：Supervisor /info 的 hostname（bashio::info.hostname）。host_rc≠0 模擬讀不到。
host='homeassistant'
host_rc=0
woow_server_url_hostname() { printf '%s' "${host}"; return "${host_rc}"; }

LEGACY='http://homeassistant.local:28080'
passed=0
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { passed=$((passed + 1)); }
# opts <server_url JSON value>：其他設定照預設，帶一個 token 確認不會進記錄
opts() { jq -n --argjson v "$1" '{server_url: $v, magic_dns_base_domain: "ts.local", ngrok_authtoken: "fake-token"} | with_entries(select(.value != "__absent__"))' > "${work}/options.json"; }
reset() { rm -rf "${work}/data" "${work}/log"; mkdir -p "${work}/data"; host='homeassistant'; host_rc=0; }
resolve() { ( woow_server_url "${work}/options.json" "${work}/data" ); }
got() { jq -r '.server_url' "${work}/options.json"; }
locked() { cat "${work}/data/.woow_server_url" 2>/dev/null || true; }
db() { : > "${work}/data/db.sqlite"; }

# 1. 全新安裝、留空、官方機（主機名稱 homeassistant）：和 0.1.9 的預設值完全相同
reset; opts '""'
resolve
[[ "$(got)" == "${LEGACY}" ]] || fail "empty on homeassistant: got $(got)"
[[ "$(locked)" == "${LEGACY}" ]] || fail 'empty on homeassistant: lock'
pass

# 2. 全新安裝、留空、品牌機（主機名稱 simon）
reset; opts '""'; host='simon'
resolve
[[ "$(got)" == 'http://simon.local:28080' ]] || fail "empty on simon: got $(got)"
[[ "$(locked)" == 'http://simon.local:28080' ]] || fail 'empty on simon: lock'
grep -q '^INFO .*http://simon.local:28080' "${work}/log" || fail 'empty on simon: info line'
pass

# 3. 出貨備份還原到品牌機：設定頁存的是 0.1.9 的預設值、data 已清空 → 也用主機名稱
reset; opts "\"${LEGACY}\""; host='simon'
resolve
[[ "$(got)" == 'http://simon.local:28080' ]] || fail "legacy on fresh simon: got $(got)"
pass

# 4. 欄位不存在或是 null（Supervisor 沒存這個 key）也算留空
for v in '"__absent__"' 'null' '"   "'; do
    reset; opts "${v}"; host='woowtech'
    resolve
    [[ "$(got)" == 'http://woowtech.local:28080' ]] || fail "value ${v}: got $(got)"
done
pass

# 5. 主機名稱大小寫：mDNS 不分大小寫，寫成小寫
reset; opts '""'; host='Simon'
resolve
[[ "$(got)" == 'http://simon.local:28080' ]] || fail "upper-case host: got $(got)"
pass

# 6. 資料庫建立後主機名稱改了：沿用第一次的值，裝置不必重新登入
reset; opts '""'; host='simon'
resolve; db
host='apporo'; opts '""'
resolve
[[ "$(got)" == 'http://simon.local:28080' ]] || fail "renamed after db: got $(got)"
opts "\"${LEGACY}\""
resolve
[[ "$(got)" == 'http://simon.local:28080' ]] || fail "renamed after db, legacy value: got $(got)"
pass

# 7. 第一次啟動沒成功（還沒有資料庫）：還可以跟著主機名稱改
reset; opts '""'; host='simon'
resolve
host='apporo'; opts '""'
resolve
[[ "$(got)" == 'http://apporo.local:28080' ]] || fail "no db yet: got $(got)"
[[ "$(locked)" == 'http://apporo.local:28080' ]] || fail 'no db yet: lock'
pass

# 8. 0.1.9 以前就裝好的（有資料庫、沒有記錄檔）：不論主機名稱，沿用 homeassistant.local
for v in '""' "\"${LEGACY}\"" '"__absent__"'; do
    reset; db; opts "${v}"; host='simon'
    resolve
    [[ "$(got)" == "${LEGACY}" ]] || fail "existing install ${v}: got $(got)"
    [[ "$(locked)" == "${LEGACY}" ]] || fail "existing install ${v}: lock"
    host='apporo'; opts "${v}"; resolve
    [[ "$(got)" == "${LEGACY}" ]] || fail "existing install ${v}, second start: got $(got)"
done
pass

# 9. 設定頁填的值照用，不論有沒有資料庫、主機名稱是什麼，也不寫記錄檔
for withdb in no yes; do
    reset; [[ "${withdb}" == yes ]] && db
    opts '"https://vpn.example.com"'; host='simon'
    resolve
    [[ "$(got)" == 'https://vpn.example.com' ]] || fail "explicit (db ${withdb}): got $(got)"
    [[ -z "$(locked)" ]] || fail "explicit (db ${withdb}): must not write the lock"
done
reset; opts '"http://192.168.2.25:28080"'
resolve
[[ "$(got)" == 'http://192.168.2.25:28080' ]] || fail "explicit IP: got $(got)"
pass

# 10. 讀不到主機名稱或不是合格的名稱：用 homeassistant.local 並寫 warning（不停機）
for bad in rc '' 'null' 'bad_name' '-simon' 'a.b' "$(printf 'x%.0s' {1..64})"; do
    reset; opts '""'
    if [[ "${bad}" == rc ]]; then host_rc=1; else host="${bad}"; fi
    resolve
    [[ "$(got)" == "${LEGACY}" ]] || fail "bad host '${bad}': got $(got)"
    grep -q '^WARN .*主機名稱' "${work}/log" || fail "bad host '${bad}': warning"
done
pass

# 11. 填的值不是網址（schema 從 url 改成 str? 後由這裡擋，規則同 Supervisor 的 url）：停下並說明
for bad in 'homeassistant.local:28080' 'http://' 'http:///x' 'just text'; do
    reset; opts "$(jq -n --arg v "${bad}" '$v')"
    if resolve; then fail "not a URL '${bad}': must stop"; fi
    grep -q '^NOK 設定錯誤：伺服器 URL' "${work}/log" || fail "not a URL '${bad}': message"
done
pass

# 12. 其他設定不動，token 不進記錄
reset; opts '""'; host='simon'
resolve
[[ "$(jq -r .ngrok_authtoken "${work}/options.json")" == fake-token ]] || fail 'other options kept'
[[ "$(jq -r .magic_dns_base_domain "${work}/options.json")" == ts.local ]] || fail 'other options kept'
! grep -q fake-token "${work}/log" || fail 'token must never reach the log'
pass

echo "PASS: server_url (${passed} cases)"
