# shellcheck shell=bash
# ==============================================================================
# Woow Headscale VPN：伺服器 URL（server_url）留空時用這台的主機名稱
#
# 0.1.9 以前的預設值寫死 http://homeassistant.local:28080。品牌機出貨時主機名稱
# 會改成品牌名稱（例如 simon），那時 homeassistant.local 已經不會回應這台機器。
# 0.1.10 起預設值是空的，啟動時用 Supervisor 回報的主機名稱（GET /info）組成
# http://<主機名稱>.local:28080。
#
# 裝置登入後才改 server_url，所有裝置都要重新登入（DOCS §4）。所以主機名稱只在
# 還沒有裝置的時候決定，決定後記在 data 的 .woow_server_url（隨備份走）：
#   - 設定頁填了值（0.1.9 的預設值除外）：去掉前後空白後照用，不論有沒有資料庫。
#     格式規則同 0.1.9 的 schema `url`（要有 scheme:// 與主機）。
#   - 留空（含沒有這個 key、null、只有空白），或是 0.1.9 的預設值
#     http://homeassistant.local:28080（出貨備份與 0.1.9 以前的安裝都存著它）：
#       - 有記錄檔、內容是合格的網址，而且已有資料庫：用記錄的值。之後改主機名稱也不變。
#       - 還沒有資料庫（全新安裝、清空 data 的出貨備份第一次啟動、第一次啟動沒成功）：
#         用目前的主機名稱並記下。
#       - 已有資料庫、沒有記錄檔、也沒有暫用標記（0.1.9 以前就裝好的）：用 0.1.9 的
#         預設值並記下，也就是裝置正在用的值。舊客戶不受影響。
#   - 讀不到合格的主機名稱：這次用 0.1.9 的預設值並寫一行 warning，不停機；不寫記錄檔，
#     改寫暫用標記 .woow_server_url_fallback。之後的啟動：
#       - 讀到主機名稱、資料庫裡還沒有任何裝置 → 改用主機名稱並記下，移除標記；
#       - 已經有裝置登入（它們用的是暫用的值）→ 記下 0.1.9 的預設值，移除標記；
#       - 還是讀不到、或數不出裝置數 → 這次照舊暫用，標記留著。
#   - 記錄檔的內容不是合格的網址（例如檔案損壞）：寫 warning，當成暫用標記處理。
# 主機名稱是 homeassistant 的官方機，結果和 0.1.9 完全相同。
#
# 不用 bashio::info.hostname：讀不到時 bashio 會在記錄寫 ERROR（它寫到 LOG_FD，
# 不能用 2>/dev/null 蓋掉）。這裡直接用 curl，讀不到時只寫自己的那一行 warning。
# ==============================================================================

readonly WOOW_LEGACY_SERVER_URL='http://homeassistant.local:28080'

# woow_server_url_valid <url>：規則同 Supervisor schema 的 url（scheme:// 與主機）。
woow_server_url_valid() {
    [[ "${1}" =~ ^[A-Za-z][A-Za-z0-9+.-]*://[^/?#[:space:]]+([/?#][^[:space:]]*)?$ ]]
}

# woow_server_url_hostname：印出 Supervisor /info 的 hostname；讀不到就回非 0，什麼都不印。
woow_server_url_hostname() {
    local -a curl_args=(-fsS --max-time 10 -H "Authorization: Bearer ${SUPERVISOR_TOKEN:-}")
    local api='http://supervisor' info
    if [[ -n "${SUPERVISOR_SOCKET:-}" && -S "${SUPERVISOR_SOCKET}" ]]; then
        curl_args+=(--unix-socket "${SUPERVISOR_SOCKET}")
    fi
    info=$(curl "${curl_args[@]}" "${api}/info" 2> /dev/null) || return 1
    jq -er '.data.hostname | strings' <<< "${info}" 2> /dev/null
}

# woow_server_url_nodes <db.sqlite>：印出已登入的裝置數；數不出來就回非 0。
# 映像裡沒有 sqlite3，用 Headplane 帶的 Node.js（node:sqlite，唯讀開啟）。
woow_server_url_nodes() {
    /opt/nodejs/bin/node -e '
        const { DatabaseSync } = require("node:sqlite");
        const db = new DatabaseSync(process.argv[1], { readOnly: true });
        process.stdout.write(String(db.prepare("SELECT COUNT(*) AS n FROM nodes").get().n));
    ' "${1}" 2> /dev/null
}

# woow_server_url_save <file> <value>：寫入失敗只寫 warning（不靜靜略過，也不停機）。
woow_server_url_save() {
    if ! { printf '%s' "${2}" > "${1}.tmp" && mv -f "${1}.tmp" "${1}"; } 2> /dev/null; then
        rm -f "${1}.tmp" 2> /dev/null || true
        bashio::log.warning "無法寫入 ${1}；下次啟動會重新決定伺服器 URL。"
    fi
}

# woow_server_url_host_url：印出 http://<主機名稱>.local:28080；沒有合格的主機名稱就回非 0。
woow_server_url_host_url() {
    local name
    name=$(woow_server_url_hostname) || return 1
    name=${name,,}
    [[ "${name}" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || return 1
    printf 'http://%s.local:28080' "${name}"
}

# woow_server_url <options.json> <data dir>
# 會就地把 <options.json> 的 server_url 改寫為實際使用的值。
woow_server_url() {
    local options=${1} data=${2}
    local record="${data}/.woow_server_url" marker="${data}/.woow_server_url_fallback"
    local db="${data}/db.sqlite"
    local want url='' recorded='' derived='' count=''

    want=$(jq -r '.server_url // ""' "${options}")
    want="${want#"${want%%[![:space:]]*}"}"
    want="${want%"${want##*[![:space:]]}"}"

    if [[ -n "${want}" && "${want}" != "${WOOW_LEGACY_SERVER_URL}" ]]; then
        if ! woow_server_url_valid "${want}"; then
            bashio::exit.nok "設定錯誤：伺服器 URL「${want}」不是網址，要寫成 http://<位址>:28080 或 https://<網域>。留空＝使用 http://<這台的主機名稱>.local:28080。請改正後重新啟動 add-on。"
            return 1
        fi
        url=${want}
        bashio::log.info "伺服器 URL：${url}（設定頁填的值）"
    else
        if [[ -e "${record}" ]]; then
            recorded=$(< "${record}") || recorded=''
            if ! woow_server_url_valid "${recorded}"; then
                bashio::log.warning "記錄的伺服器 URL 不是合格的網址，重新決定。"
                rm -f "${record}"
                : > "${marker}" 2> /dev/null || true
                recorded=''
            fi
        fi

        if [[ -e "${db}" && -n "${recorded}" ]]; then
            url=${recorded}
            rm -f "${marker}"
            bashio::log.info "伺服器 URL：${url}（第一次啟動時決定；之後改主機名稱不會變，要改請在設定頁填完整網址，所有裝置要重新登入）"
        elif [[ -e "${db}" && ! -e "${marker}" ]]; then
            url=${WOOW_LEGACY_SERVER_URL}
            woow_server_url_save "${record}" "${url}"
            bashio::log.info "伺服器 URL：${url}（更新前就在使用的值，已登入的裝置不必重新登入）"
        else
            # 還沒有資料庫，或上次是暫用的值：只要還沒有裝置，就可以用主機名稱
            derived=$(woow_server_url_host_url) || derived=''
            if [[ -e "${db}" ]]; then
                count=$(woow_server_url_nodes "${db}") || count=''
                [[ "${count}" =~ ^[0-9]+$ ]] || count=''
            else
                count=0
            fi
            if [[ -n "${derived}" && "${count}" == 0 ]]; then
                url=${derived}
                woow_server_url_save "${record}" "${url}"
                rm -f "${marker}"
                bashio::log.info "伺服器 URL：${url}（設定頁留空，用這台的主機名稱；第一個裝置登入後就固定）"
            elif [[ -n "${count}" && "${count}" != 0 ]]; then
                url=${WOOW_LEGACY_SERVER_URL}
                woow_server_url_save "${record}" "${url}"
                rm -f "${marker}"
                bashio::log.info "伺服器 URL：${url}（暫用時已有 ${count} 個裝置登入，固定使用這個值，裝置不必重新登入）"
            else
                url=${WOOW_LEGACY_SERVER_URL}
                if ! : > "${marker}" 2> /dev/null; then
                    bashio::log.warning "無法寫入 ${marker}。"
                fi
                if [[ -z "${derived}" ]]; then
                    bashio::log.warning "讀不到合格的主機名稱，伺服器 URL 暫用 ${url}；還沒有裝置登入前，之後的啟動會再試主機名稱。建議在設定頁填 http://<這台的 IP>:28080。"
                else
                    bashio::log.warning "數不出已登入的裝置數，伺服器 URL 暫用 ${url}，下次啟動再試（裝置登入後才改網址，所有裝置都要重新登入）。"
                fi
            fi
        fi
    fi

    jq --arg url "${url}" '.server_url = $url' "${options}" > "${options}.tmp" \
        && mv -f "${options}.tmp" "${options}"
}
