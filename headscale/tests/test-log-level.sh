#!/usr/bin/env bash
# Boots the BUILT add-on image under a stand-in Supervisor once per log_level and checks:
#  - the container keeps running (warn used to stop it: "FATAL: Unknown log_level: warn");
#  - Headscale's config.yaml gets the chosen level;
#  - a fake ngrok authtoken never appears in the container log (trace used to print the
#    whole options JSON through bashio::config / bashio::jq).
# Needs docker. Usage: bash headscale/tests/test-log-level.sh <image> [level ...]
set -euo pipefail

image=${1:?usage: test-log-level.sh <image> [level ...]}
shift
levels=("$@")
[[ ${#levels[@]} -gt 0 ]] || levels=(trace debug info warn error)

work=$(mktemp -d)
tag="woow-headscale-loglevel-$$"
cleanup() {
    docker rm -f "${tag}-app" "${tag}-sup" > /dev/null 2>&1 || true
    docker network rm "${tag}" > /dev/null 2>&1 || true
    rm -rf "${work}"
}
trap cleanup EXIT

fake_token="woowfake$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
cat > "${work}/supervisor.py" <<'PYTHON'
import json, os
from http.server import BaseHTTPRequestHandler, HTTPServer

OPTIONS = {
    "server_url": "http://homeassistant.local:28080",
    "log_level": os.environ["LEVEL"],
    "ipv4_prefix": "100.64.0.0/10",
    "ipv6_prefix": "fd7a:115c:a1e0::/48",
    "magic_dns_base_domain": "ts.local",
    "magic_dns": True,
    "dns_nameservers": "cloudflare",
    "node_expiry": "0",
    "create_default_user": True,
    "ngrok_enabled": False,
    "ngrok_authtoken": os.environ["FAKE_TOKEN"],
    "ngrok_mode": "http",
    "ngrok_domain": "",
}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.path == "/addons/self/options/config":
            data = OPTIONS
        elif self.path == "/addons/self/info":
            data = {"ingress_entry": "/api/hassio_ingress/test", "options": OPTIONS,
                    "name": "Woow Headscale VPN", "version": "test", "update_available": False}
        else:
            data = {}
        body = json.dumps({"result": "ok", "data": data}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    do_POST = do_GET


HTTPServer(("0.0.0.0", 80), Handler).serve_forever()
PYTHON

docker network create "${tag}" > /dev/null
for level in "${levels[@]}"; do
    docker rm -f "${tag}-app" "${tag}-sup" > /dev/null 2>&1 || true
    docker run -d --name "${tag}-sup" --network "${tag}" --network-alias supervisor \
        -e LEVEL="${level}" -e FAKE_TOKEN="${fake_token}" \
        -v "${work}/supervisor.py:/supervisor.py:ro" python:3.12-alpine python -u /supervisor.py > /dev/null
    for _ in $(seq 1 30); do
        docker exec "${tag}-sup" wget -qO /dev/null http://127.0.0.1/ 2> /dev/null && break
        sleep 1
    done
    docker run -d --name "${tag}-app" --network "${tag}" -e SUPERVISOR_TOKEN=test "${image}" > /dev/null

    ok=false
    for _ in $(seq 1 60); do
        if docker exec "${tag}-app" curl -fs http://127.0.0.1:8080/health > /dev/null 2>&1; then
            ok=true
            break
        fi
        [[ "$(docker inspect -f '{{.State.Running}}' "${tag}-app")" == true ]] || break
        sleep 2
    done
    logs=$(docker logs "${tag}-app" 2>&1)
    if ! ${ok}; then
        sed "s/${fake_token}/<FAKE>/g; s/^/  log: /" <<< "${logs}" >&2
        echo "FAIL: ${level}: add-on did not come up" >&2
        exit 1
    fi
    got=$(docker exec "${tag}-app" yq -r '.log.level' /etc/headscale/config.yaml)
    [[ "${got}" == "${level}" ]] || { echo "FAIL: ${level}: config.yaml log.level=${got}" >&2; exit 1; }
    hits=$(grep -c -F "${fake_token}" <<< "${logs}" || true)
    [[ "${hits}" == 0 ]] || { echo "FAIL: ${level}: fake ngrok authtoken in the container log ${hits} times" >&2; exit 1; }
    docker exec "${tag}-app" test ! -e /tmp/options.json || { echo "FAIL: ${level}: /tmp/options.json left behind" >&2; exit 1; }
    echo "PASS: ${level}: running, config.yaml log.level=${got}, token in log 0"
done
