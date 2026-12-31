# shellcheck shell=bash
# ==============================================================================
# Woow Headscale VPN：伺服器 URL（server_url）留空時用這台的主機名稱
#
# 0.1.9 以前的預設值寫死 http://homeassistant.local:28080。品牌機出貨時主機名稱
# 會改成品牌名稱（例如 simon），那時 homeassistant.local 已經不會回應這台機器。
# 0.1.10 起預設值是空的，啟動時用 Supervisor 回報的主機名稱
# （bashio::info.hostname）組成 http://<主機名稱>.local:28080。
#
# 裝置登入後才改 server_url，所有裝置都要重新登入（DOCS §4）。所以主機名稱只在
# Headscale 建立資料庫（db.sqlite）之前決定，與網段鎖定（prefix-lock.sh）相同：
#   - 設定頁填了值（0.1.9 的預設值除外）：照用，不論有沒有資料庫。格式規則同
#     0.1.9 的 schema `url`（Supervisor 的 url 型別：要有 scheme:// 與主機）。
#   - 留空（含沒有這個 key、null、只有空白），或是 0.1.9 的預設值
#     http://homeassistant.local:28080（出貨備份與 0.1.9 以前的安裝都存著它）：
#       - 還沒有資料庫（全新安裝、清空 data 的出貨備份第一次啟動、第一次啟動沒成功）：
#         用目前的主機名稱，記在 data 的 .woow_server_url（隨備份走）。
#       - 已有資料庫、有記錄檔：用記錄的值。之後改主機名稱也不變。
#       - 已有資料庫、沒有記錄檔（0.1.9 以前就裝好的）：用 0.1.9 的預設值並記下，
#         也就是裝置正在用的值。舊客戶不受影響。
#   - 讀不到主機名稱或不是合格的主機名稱：用 0.1.9 的預設值並寫 warning，不停機。
# 主官方機的主機名稱是 homeassistant，結果和 0.1.9 完全相同。
# ==============================================================================

readonly WOOW_LEGACY_SERVER_URL='http://homeassistant.local:28080'

# woow_server_url_hostname：Supervisor /info 的 hostname。測試時換掉。
woow_server_url_hostname() {
    bashio::info.hostname
}

# woow_server_url <options.json> <data dir>
# 會就地把 <options.json> 的 server_url 改寫為實際使用的值。
woow_server_url() {
    local options=${1} data=${2}
    local lock="${data}/.woow_server_url"
    local want trimmed url name

    want=$(jq -r '.server_url // ""' "${options}")
    trimmed="${want#"${want%%[![:space:]]*}"}"
    trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"

    if [[ -n "${trimmed}" && "${trimmed}" != "${WOOW_LEGACY_SERVER_URL}" ]]; then
        if ! [[ "${want}" =~ ^[A-Za-z][A-Za-z0-9+.-]*://[^/?#[:space:]]+ ]]; then
            bashio::exit.nok "設定錯誤：伺服器 URL「${want}」不是網址，要寫成 http://<位址>:28080 或 https://<網域>。留空＝使用 http://<這台的主機名稱>.local:28080。請改正後重新啟動 add-on。"
            return 1
        fi
        url=${want}
        bashio::log.info "伺服器 URL：${url}（設定頁填的值）"
    elif [[ -e "${data}/db.sqlite" && -s "${lock}" ]]; then
        url=$(< "${lock}")
        bashio::log.info "伺服器 URL：${url}（第一次啟動時以主機名稱決定；之後改主機名稱不會變，要改請在設定頁填完整網址，所有裝置要重新登入）"
    elif [[ -e "${data}/db.sqlite" ]]; then
        url=${WOOW_LEGACY_SERVER_URL}
        printf '%s' "${url}" > "${lock}.tmp" && mv -f "${lock}.tmp" "${lock}"
        bashio::log.info "伺服器 URL：${url}（更新前就在使用的值，已登入的裝置不必重新登入）"
    else
        name=$(woow_server_url_hostname 2>/dev/null) || name=''
        name=${name,,}
        if [[ "${name}" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ && "${name}" != 'null' ]]; then
            url="http://${name}.local:28080"
            bashio::log.info "伺服器 URL：${url}（設定頁留空，用這台的主機名稱 ${name}；Headscale 建立資料庫後就固定）"
        else
            url=${WOOW_LEGACY_SERVER_URL}
            bashio::log.warning "讀不到合格的主機名稱（「${name}」），伺服器 URL 用 ${url}。建議在設定頁填 http://<這台的 IP>:28080。"
        fi
        printf '%s' "${url}" > "${lock}.tmp" && mv -f "${lock}.tmp" "${lock}"
    fi

    jq --arg url "${url}" '.server_url = $url' "${options}" > "${options}.tmp" \
        && mv -f "${options}.tmp" "${options}"
}
