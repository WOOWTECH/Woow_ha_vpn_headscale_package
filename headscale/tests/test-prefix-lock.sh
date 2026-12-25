#!/usr/bin/env bash
# IPv4／IPv6 網段只在第一次啟動時決定（rootfs/usr/lib/woow-headscale/prefix-lock.sh）。
# 不需要 docker：用假的 bashio::log.*／bashio::exit.nok 與假的 Supervisor 回寫，只要 jq 與 yq（mikefarah v4）。
# Usage: bash headscale/tests/test-prefix-lock.sh
set -euo pipefail

addon_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT

bashio::log.info() { printf 'INFO %s\n' "$*" >> "${work}/log"; }
bashio::log.warning() { printf 'WARN %s\n' "$*" >> "${work}/log"; }
bashio::exit.nok() { printf 'NOK %s\n' "$*" >> "${work}/log"; exit 1; }
# shellcheck source=/dev/null
source "${addon_dir}/rootfs/usr/lib/woow-headscale/prefix-lock.sh"
woow_prefix_revert_options() { printf '%s %s\n' "$1" "$2" >> "${work}/reverted"; }

fail() { echo "FAIL: $*" >&2; exit 1; }
opts() { jq -n --arg v4 "$1" --arg v6 "$2" '{ipv4_prefix: $v4, ipv6_prefix: $v6, ngrok_authtoken: "fake-token"}' > "${work}/options.json"; }
reset() { rm -rf "${work}/data" "${work}/etc" "${work}/log" "${work}/reverted"; mkdir -p "${work}/data" "${work}/etc"; }
got() { jq -r "$1" "${work}/options.json"; }
lock() { woow_prefix_lock "${work}/options.json" "${work}/data" "${work}/etc/config.yaml"; }

# 1. 全新安裝：記錄設定頁的值，照用，不回寫
reset; opts 100.100.0.0/16 fd7a:115c:a1e0:ab12::/64
lock
[[ "$(jq -r .v4 "${work}/data/.woow_prefixes.json")" == 100.100.0.0/16 ]] || fail 'fresh: lock v4'
[[ "$(got .ipv4_prefix)" == 100.100.0.0/16 ]] || fail 'fresh: options v4'
[[ ! -e "${work}/reverted" ]] || fail 'fresh: must not revert'

# 1b. Headscale 還沒建立資料庫（第一次啟動沒成功）：還可以改
opts 100.101.0.0/16 fd7a:115c:a1e0:ab13::/64
lock
[[ "$(jq -r .v4 "${work}/data/.woow_prefixes.json")" == 100.101.0.0/16 ]] || fail 'no db yet: new value recorded'
[[ "$(got .ipv6_prefix)" == fd7a:115c:a1e0:ab13::/64 ]] || fail 'no db yet: options v6'
[[ ! -e "${work}/reverted" ]] || fail 'no db yet: must not revert'

# 2. 資料庫已建立後改網段：不套用、用記錄值、回寫設定頁、寫 warning
: > "${work}/data/db.sqlite"
opts 100.96.0.0/12 fd7a:115c:a1e0:ab00::/56
lock
[[ "$(got .ipv4_prefix)" == 100.101.0.0/16 ]] || fail 'changed: v4 must stay locked'
[[ "$(got .ipv6_prefix)" == fd7a:115c:a1e0:ab13::/64 ]] || fail 'changed: v6 must stay locked'
[[ "$(got .ngrok_authtoken)" == fake-token ]] || fail 'changed: other options kept'
[[ "$(cat "${work}/reverted")" == '100.101.0.0/16 fd7a:115c:a1e0:ab13::/64' ]] || fail 'changed: revert'
grep -q '^WARN .*不會套用' "${work}/log" || fail 'changed: warning'
! grep -q fake-token "${work}/log" || fail 'token must never reach the log'

# 2b. 改回原值後：不再回寫
rm -f "${work}/reverted"; opts 100.101.0.0/16 fd7a:115c:a1e0:ab13::/64
lock
[[ ! -e "${work}/reverted" ]] || fail 'unchanged: must not revert'

# 3. 0.1.7 以前安裝（有 db、沒有記錄檔）：記錄上次 config.yaml 實際生效的網段
reset; : > "${work}/data/db.sqlite"
printf 'prefixes:\n  v4: "100.96.0.0/12"\n  v6: "fd7a:115c:a1e0:ab00::/56"\n' > "${work}/etc/config.yaml"
opts 100.64.0.0/10 fd7a:115c:a1e0::/48
lock
[[ "$(got .ipv4_prefix)" == 100.96.0.0/12 ]] || fail 'upgrade: keeps the prefix in use'
[[ "$(cat "${work}/reverted")" == '100.96.0.0/12 fd7a:115c:a1e0:ab00::/56' ]] || fail 'upgrade: settings page set back to the prefix in use'

# 4. 0.1.7 以前安裝、設定沒改過：不回寫
reset; : > "${work}/data/db.sqlite"
printf 'prefixes:\n  v4: "100.64.0.0/10"\n  v6: "fd7a:115c:a1e0::/48"\n' > "${work}/etc/config.yaml"
opts 100.64.0.0/10 fd7a:115c:a1e0::/48
lock
[[ ! -e "${work}/reverted" ]] || fail 'upgrade unchanged: must not revert'
[[ "$(jq -r .v6 "${work}/data/.woow_prefixes.json")" == fd7a:115c:a1e0::/48 ]] || fail 'upgrade unchanged: lock v6'

# 5. 格式檢查（與 PaaS tailnet_prefix_v4／v6 相同的規則；PaaS 測試 test_tailnet_prefixes 的案例）
for ok in 100.64.0.0/10 100.100.0.0/16 100.127.255.0/24 100.100.10.0/24 100.100.100.0/24 100.100.200.0/22; do
    woow_prefix_check 4 "${ok}" > /dev/null || fail "v4 ${ok} must pass"
done
for ok in fd7a:115c:a1e0::/48 fd7a:115c:a1e0:0::/48 fd7a:115c:a1e0:ab12::/64 FD7A:115C:A1E0:AB00::/56 \
          fd7a:115c:a1e0:0:0:0:0:0/48 fd7a:115c:a1e0:ab12:3400::/72; do
    woow_prefix_check 6 "${ok}" > /dev/null || fail "v6 ${ok} must pass"
done
declare -A bad4=(
    [10.0.0.0/8]='100.64.0.0/10 之內'
    [100.0.0.0/8]='100.64.0.0/10 之內'
    [100.100.1.5/16]='100.100.0.0/16'
    [100.64.0.0/25]='/24'
    [100.64.0.0]='要寫成網段'
    [fd7a:115c:a1e0::/48]='不是 IPv4'
    ['100.64.0.0/10; rm -rf /']='前綴長度不正確'
    [100.64.0.256/24]='不是 IPv4'
    [100.64.0.0/33]='前綴長度不正確'
    [100.100.00.0/16]='不是 IPv4'
    [100.064.0.0/10]='不是 IPv4'
    [100.100.0.00/16]='不是 IPv4'
    [100.100.01.0/24]='不是 IPv4'
)
for raw in "${!bad4[@]}"; do
    if msg=$(woow_prefix_check 4 "${raw}"); then fail "v4 ${raw} must fail"; fi
    [[ "${msg}" == *"${bad4[${raw}]}"* ]] || fail "v4 ${raw}: message '${msg}' lacks '${bad4[${raw}]}'"
done
declare -A bad6=(
    [fd00::/48]='fd7a:115c:a1e0::/48 之內'
    [fd7a:115c:a1e0::1/64]='fd7a:115c:a1e0::/64'
    [fd7a:115c:a1e0:ab12:3456::/56]='fd7a:115c:a1e0:ab00::/56'
    [fd7a:115c:a1e0::/124]='/120'
    [fd7a:115c::/32]='fd7a:115c:a1e0::/48 之內'
    [100.64.0.0/10]='不是 IPv6'
    [fd7a:115c:a1e0:::/48]='不是 IPv6'
    [fd7a::a1e0::/48]='不是 IPv6'
    [fd7a:115c:a1e0:0:0:0:0/48]='不是 IPv6'
    [fd7a:115c:a1e0:12345::/64]='不是 IPv6'
)
for raw in "${!bad6[@]}"; do
    if msg=$(woow_prefix_check 6 "${raw}"); then fail "v6 ${raw} must fail"; fi
    [[ "${msg}" == *"${bad6[${raw}]}"* ]] || fail "v6 ${raw}: message '${msg}' lacks '${bad6[${raw}]}'"
done

# 6. 全新安裝格式不對：停下並說明，不寫記錄檔
reset; opts 100.100.1.5/16 fd7a:115c:a1e0::/48
if (lock); then fail 'fresh invalid v4 must stop'; fi
grep -q '^NOK 設定錯誤：IPv4 網段.*100.100.0.0/16' "${work}/log" || fail 'fresh invalid v4: message'
[[ ! -e "${work}/data/.woow_prefixes.json" ]] || fail 'fresh invalid: no lock written'
reset; opts 100.64.0.0/10 fd00::/48
if (lock); then fail 'fresh invalid v6 must stop'; fi
grep -q '^NOK 設定錯誤：IPv6 網段' "${work}/log" || fail 'fresh invalid v6: message'

# 7. 資料庫已建立後，設定頁填了格式不對的值：照樣用記錄值並回寫（不停機）
reset; : > "${work}/data/db.sqlite"
printf '{"v4":"100.64.0.0/10","v6":"fd7a:115c:a1e0::/48"}' > "${work}/data/.woow_prefixes.json"
opts 10.0.0.0/8 fd00::/48
lock
[[ "$(got .ipv4_prefix)" == 100.64.0.0/10 ]] || fail 'locked invalid: keeps lock'
[[ -s "${work}/reverted" ]] || fail 'locked invalid: reverted'

echo 'PASS: prefix lock'
