#!/usr/bin/env bash
set -euo pipefail

SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
SCRIPT_NAME="$(basename "$SCRIPT_PATH")"
RUN_TS="$(date +%Y%m%d-%H%M%S)"
BACKUP_ROOT="/var/backups/vpn-deploy/${RUN_TS}"
FILES_BACKUP_DIR="${BACKUP_ROOT}/files"
STATE_FILE="/var/lib/vpn-deploy/state.env"
ROLE_ARG=""

COLOR_RESET="\033[0m"; COLOR_BLUE="\033[1;34m"; COLOR_GREEN="\033[1;32m"; COLOR_YELLOW="\033[1;33m"; COLOR_RED="\033[1;31m"
NODE1_DONE=0; NODE2_DONE=0; NODE2_AUTO_CONFIG_OK=0; NODE2_API_ATTEMPTED=0

NODE1_DOMAIN=""; NODE1_HOST=""; NODE1_SUBSCRIPTION_ENABLED="yes"; NODE1_SUB_PORT="2096"; NODE1_CERT_EMAIL=""
SNI_LIST=""; NODE2_BACKEND_IP=""; NODE2_BACKEND_PORT="8443"; NODE2_HOST=""; NODE2_PANEL_HOST=""
NODE2_PANEL_PORT=""; NODE2_INBOUND_PORT="8443"; NODE2_SNI_LIST=""; NODE2_DEST="google.com:443"; NODE2_SHORT_ID=""
NODE2_CLIENT_NAME="vpn-client"; NODE1_EXTERNAL_ADDRESS=""; NODE1_EXTERNAL_PORT="443"; NODE2_SUB_URI="/sub/"; NODE2_SUB_ROOT=""
NODE2_PANEL_USER="admin"; NODE2_PANEL_PASS=""; NODE2_UUID=""; NODE2_REALITY_PRIVATE_KEY=""; NODE2_REALITY_PUBLIC_KEY=""
NODE2_PRIMARY_SNI=""; NODE2_CLIENT_URL=""; NODE2_SUBSCRIPTION_URL=""; NODE2_PANEL_SCHEME="http"

trap 'log_error "Command failed at line $LINENO"; exit 1' ERR
log_info(){ printf "%b[INFO]%b %s\n" "$COLOR_BLUE" "$COLOR_RESET" "$*"; }
log_ok(){ printf "%b[OK]%b %s\n" "$COLOR_GREEN" "$COLOR_RESET" "$*"; }
log_warn(){ printf "%b[WARN]%b %s\n" "$COLOR_YELLOW" "$COLOR_RESET" "$*"; }
log_error(){ printf "%b[ERROR]%b %s\n" "$COLOR_RED" "$COLOR_RESET" "$*" >&2; }
die(){ log_error "$*"; exit 1; }
ensure_dir(){ mkdir -p "$1"; }
prompt_default(){ local p="$1" d="$2" o=""; read -r -p "${p} [${d}]: " o || true; [[ -z "$o" ]] && printf "%s" "$d" || printf "%s" "$o"; }
prompt_secret(){ local p="$1" o=""; read -r -s -p "${p}: " o || true; printf "\n" >&2; printf "%s" "$o"; }
prompt_confirm(){ local p="$1" d="${2:-yes}" s="[Y/n]" a=""; [[ "$d" == "no" ]] && s="[y/N]"; read -r -p "${p} ${s}: " a || true; a="${a,,}"; [[ -z "$a" ]] && a="$d"; [[ "$a" == "y" || "$a" == "yes" ]]; }
normalize_csv(){ echo "$1" | tr ',' '\n' | sed -E 's/^[[:space:]]+|[[:space:]]+$//g' | sed '/^$/d'; }
validate_port(){ [[ "$1" =~ ^[0-9]+$ ]] && (( "$1" >= 1 && "$1" <= 65535 )); }
validate_domain(){ [[ "$1" =~ ^([a-zA-Z0-9-]+\.)+[a-zA-Z]{2,63}$ ]]; }
validate_host(){ [[ "$1" =~ ^[0-9a-zA-Z._:-]+$ ]]; }
validate_sni_csv(){ local s; while IFS= read -r s; do [[ -n "$s" ]] || return 1; validate_domain "$s" || return 1; done < <(normalize_csv "$1"); }
require_root(){ [[ "${EUID:-$(id -u)}" -eq 0 ]] || die "Run script as root."; }

detect_os(){
  [[ -f /etc/os-release ]] || die "/etc/os-release not found."
  # shellcheck disable=SC1091
  source /etc/os-release
  local id_l="${ID,,}"; [[ "$id_l" == "ubuntu" || "$id_l" == "debian" ]] || die "Unsupported OS: ${ID}. Supported: Ubuntu/Debian."
  log_ok "Detected OS: ${PRETTY_NAME}"
}

package_installed(){ dpkg -s "$1" >/dev/null 2>&1; }
install_package_if_missing(){ local p="$1"; package_installed "$p" && { log_info "Package already installed: ${p}"; return 0; }; log_info "Installing package: ${p}"; DEBIAN_FRONTEND=noninteractive apt-get install -y "$p" >/dev/null; log_ok "Installed package: ${p}"; }
install_packages_if_missing(){ local miss=() p; for p in "$@"; do package_installed "$p" || miss+=("$p"); done; ((${#miss[@]}==0)) && { log_ok "All required packages are already installed."; return 0; }; log_info "Updating apt package index..."; DEBIAN_FRONTEND=noninteractive apt-get update -y >/dev/null; for p in "${miss[@]}"; do install_package_if_missing "$p"; done; }
backup_file(){ local f="$1"; [[ -f "$f" ]] || return 0; ensure_dir "$FILES_BACKUP_DIR"; local t="${FILES_BACKUP_DIR}/${f#/}.bak"; ensure_dir "$(dirname "$t")"; cp -a "$f" "$t"; log_info "Backup created: ${t}"; }
backup_command_output(){ local o="$1"; shift; ensure_dir "$BACKUP_ROOT"; "$@" >"$o" 2>&1 || true; }
save_state_key(){ local k="$1" v="$2"; ensure_dir "$(dirname "$STATE_FILE")"; touch "$STATE_FILE"; if grep -qE "^${k}=" "$STATE_FILE"; then sed -i -E "s|^${k}=.*|${k}='${v//\'/\'\\\'\'}'|g" "$STATE_FILE"; else printf "%s='%s'\n" "$k" "${v//\'/\'\\\'\'}" >>"$STATE_FILE"; fi; }
load_state_if_exists(){ [[ -f "$STATE_FILE" ]] && source "$STATE_FILE"; }
ensure_line_in_file(){ local f="$1" l="$2"; grep -Fqx "$l" "$f" 2>/dev/null && return 0; backup_file "$f"; printf "\n%s\n" "$l" >>"$f"; log_ok "Added line to ${f}: ${l}"; }
write_file_atomic(){ local t="$1" c="$2" tmp; tmp="$(mktemp)"; printf "%s\n" "$c" >"$tmp"; [[ -f "$t" ]] && backup_file "$t"; ensure_dir "$(dirname "$t")"; mv "$tmp" "$t"; }
ensure_ufw_rule(){ local r="$1"; ufw status 2>/dev/null | grep -Fq "$r" && { log_info "UFW rule already present: ${r}"; return 0; }; ufw allow "$r" >/dev/null; log_ok "UFW allow ${r}"; }

ensure_nginx_stream_support(){
  log_info "Validating nginx stream support..."
  nginx -V 2>&1 | grep -q "with-stream" || die "nginx lacks stream support."
  nginx -V 2>&1 | grep -q "with-stream_ssl_preread_module" || die "nginx lacks ssl_preread module."
  ensure_dir "/etc/nginx/stream-conf.d"
  ensure_line_in_file "/etc/nginx/nginx.conf" "include /etc/nginx/stream-conf.d/*.conf;"
  log_ok "nginx stream and ssl_preread support are available."
}
validate_nginx(){ nginx -t >/dev/null; log_ok "nginx config test passed."; }

issue_or_reuse_cert(){
  local d="$1" e="$2"
  [[ -f "/etc/letsencrypt/live/${d}/fullchain.pem" && -f "/etc/letsencrypt/live/${d}/privkey.pem" ]] && { log_ok "Reusing existing Let's Encrypt cert for ${d}."; return 0; }
  ensure_ufw_rule "80/tcp"; systemctl enable nginx >/dev/null 2>&1 || true; systemctl start nginx >/dev/null 2>&1 || true
  log_info "Issuing Let's Encrypt cert for ${d}..."
  [[ -n "$e" ]] && certbot certonly --nginx --non-interactive --agree-tos -m "$e" -d "$d" || certbot certonly --nginx --non-interactive --agree-tos --register-unsafely-without-email -d "$d"
  log_ok "Certificate issued for ${d}."
}

build_stream_bridge_conf(){
  local h="$1" p="$2" csv="$3" map="" s
  while IFS= read -r s; do map+="    ${s} ${h}:${p};"$'\n'; done < <(normalize_csv "$csv")
  cat <<EOF
stream {
    log_format stream_basic '\$remote_addr [\$time_local] '
                            '\$protocol \$status \$bytes_sent \$bytes_received '
                            '\$session_time "\$ssl_preread_server_name" -> \$upstream_addr';
    access_log /var/log/nginx/stream-access.log stream_basic;
    map \$ssl_preread_server_name \$backend {
${map}    default 127.0.0.1:44444;
    }
    server {
        listen 443;
        proxy_pass \$backend;
        ssl_preread on;
    }
}
EOF
}

configure_node1_nginx_stream(){ local c; c="$(build_stream_bridge_conf "$NODE2_BACKEND_IP" "$NODE2_BACKEND_PORT" "$SNI_LIST")"; write_file_atomic "/etc/nginx/stream-conf.d/bridge.conf" "$c"; log_ok "Configured stream bridge: /etc/nginx/stream-conf.d/bridge.conf"; }
build_subscription_conf(){ local cert="/etc/letsencrypt/live/${NODE1_DOMAIN}/fullchain.pem" key="/etc/letsencrypt/live/${NODE1_DOMAIN}/privkey.pem"; cat <<EOF
server {
    listen ${NODE1_SUB_PORT} ssl;
    server_name ${NODE1_DOMAIN};
    ssl_certificate ${cert};
    ssl_certificate_key ${key};
    ssl_session_timeout 1d;
    ssl_session_cache shared:SSL:10m;
    ssl_protocols TLSv1.2 TLSv1.3;
    location / {
        proxy_pass https://${NODE2_PANEL_HOST}:${NODE1_SUB_PORT};
        proxy_ssl_server_name on;
        proxy_ssl_name ${NODE2_PANEL_HOST};
        proxy_http_version 1.1;
        proxy_set_header Host ${NODE2_PANEL_HOST};
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header Connection "";
    }
}
EOF
}
configure_node1_subscription_proxy(){ local f="/etc/nginx/conf.d/subscription.conf"; if [[ "$NODE1_SUBSCRIPTION_ENABLED" != "yes" ]]; then [[ -f "$f" ]] && { backup_file "$f"; rm -f "$f"; log_warn "Subscription proxy disabled, existing ${f} removed."; } || log_info "Subscription proxy disabled."; return 0; fi; local c; c="$(build_subscription_conf)"; write_file_atomic "$f" "$c"; log_ok "Configured subscription reverse proxy: ${f}"; }
validate_ports(){ local p="$1"; ss -tulpn | grep -Eq "LISTEN.*:${p}\b" && log_ok "Port ${p} is listening." || log_warn "Port ${p} is not listening yet."; }
validate_subscription_url(){ [[ "$NODE1_SUBSCRIPTION_ENABLED" == "yes" ]] || return 0; local u="https://${NODE1_DOMAIN}:${NODE1_SUB_PORT}/"; curl -kfsS --max-time 10 "$u" >/dev/null 2>&1 && log_ok "Subscription endpoint reachable: ${u}" || log_warn "Could not validate URL now: ${u}"; }
save_node1_artifacts(){ ensure_dir "$BACKUP_ROOT"; backup_file "/etc/nginx/nginx.conf"; backup_file "/etc/nginx/stream-conf.d/bridge.conf"; [[ -f "/etc/nginx/conf.d/subscription.conf" ]] && backup_file "/etc/nginx/conf.d/subscription.conf"; backup_command_output "${BACKUP_ROOT}/nginx-T.txt" nginx -T; backup_command_output "${BACKUP_ROOT}/ufw-status-verbose.txt" ufw status verbose; backup_command_output "${BACKUP_ROOT}/ss-tulpn.txt" ss -tulpn; }

configure_node1_flow(){
  require_root; detect_os
  install_packages_if_missing curl wget nginx libnginx-mod-stream ufw certbot python3-certbot-nginx ca-certificates openssl jq openssh-client
  log_info "NODE1 setup (frontend / nginx bridge / subscription proxy) started."
  while true; do NODE1_DOMAIN="$(prompt_default "NODE1 domain (example: node1.example.com)" "${NODE1_DOMAIN:-}")"; validate_domain "$NODE1_DOMAIN" && break; log_warn "Invalid domain format."; done
  while true; do NODE2_BACKEND_IP="$(prompt_default "NODE2 backend host/IP" "${NODE2_BACKEND_IP:-}")"; validate_host "$NODE2_BACKEND_IP" && break; log_warn "Invalid host value."; done
  while true; do NODE2_BACKEND_PORT="$(prompt_default "NODE2 inbound port" "${NODE2_BACKEND_PORT}")"; validate_port "$NODE2_BACKEND_PORT" && break; log_warn "Port must be 1..65535."; done
  while true; do SNI_LIST="$(prompt_default "Allowed SNI list (comma-separated)" "${SNI_LIST:-google.com,www.google.com}")"; validate_sni_csv "$SNI_LIST" && break; log_warn "SNI list contains invalid domain values."; done
  if prompt_confirm "Enable subscription reverse proxy?" "${NODE1_SUBSCRIPTION_ENABLED}"; then NODE1_SUBSCRIPTION_ENABLED="yes"; NODE2_PANEL_HOST="$(prompt_default "NODE2 panel host/domain for subscription proxy" "${NODE2_PANEL_HOST:-$NODE2_BACKEND_IP}")"; while true; do NODE1_SUB_PORT="$(prompt_default "Subscription port" "${NODE1_SUB_PORT}")"; validate_port "$NODE1_SUB_PORT" && break; log_warn "Port must be 1..65535."; done; else NODE1_SUBSCRIPTION_ENABLED="no"; fi
  NODE1_CERT_EMAIL="$(prompt_default "Let's Encrypt email (optional)" "${NODE1_CERT_EMAIL:-}")"; NODE1_HOST="$NODE1_DOMAIN"; NODE2_HOST="$NODE2_BACKEND_IP"
  ensure_nginx_stream_support; configure_node1_nginx_stream; ensure_ufw_rule "443/tcp"; [[ "$NODE1_SUBSCRIPTION_ENABLED" == "yes" ]] && ensure_ufw_rule "${NODE1_SUB_PORT}/tcp"
  validate_nginx; systemctl enable nginx >/dev/null; systemctl restart nginx
  issue_or_reuse_cert "$NODE1_DOMAIN" "$NODE1_CERT_EMAIL"; configure_node1_subscription_proxy
  validate_nginx; systemctl restart nginx; systemctl is-active --quiet nginx || die "nginx service is not active."
  validate_ports "443"; [[ "$NODE1_SUBSCRIPTION_ENABLED" == "yes" ]] && validate_ports "$NODE1_SUB_PORT"; validate_subscription_url; save_node1_artifacts
  save_state_key "NODE1_DOMAIN" "$NODE1_DOMAIN"; save_state_key "NODE1_SUB_PORT" "$NODE1_SUB_PORT"; save_state_key "NODE1_SUBSCRIPTION_ENABLED" "$NODE1_SUBSCRIPTION_ENABLED"
  NODE1_DONE=1; log_ok "NODE1 setup completed successfully."
}

is_3xui_installed(){ command -v x-ui >/dev/null 2>&1 || [[ -x /usr/local/x-ui/x-ui ]] || systemctl list-unit-files | grep -Eq "^x-ui\.service"; }
install_3xui_mhsanaei(){ local a="${1:-auto}" url="https://raw.githubusercontent.com/mhsanaei/3x-ui/master/install.sh"; if is_3xui_installed; then log_warn "3x-ui appears to be already installed."; if [[ "$a" == "auto" ]]; then echo "Choose 3x-ui action: [skip/update/reuse]"; read -r -p "Action [reuse]: " a || true; a="${a:-reuse}"; fi; a="${a,,}"; case "$a" in skip) log_warn "Skipping NODE2 installation/config as requested."; return 2 ;; reuse) log_info "Reusing existing 3x-ui installation."; return 0 ;; update) log_info "Updating existing 3x-ui via official installer." ;; *) die "Unknown action: ${a}" ;; esac; fi; install_packages_if_missing curl wget ca-certificates jq openssl; log_info "Installing/updating official 3x-ui from MHSanaei..."; bash <(curl -fsSL "$url"); systemctl enable x-ui >/dev/null 2>&1 || true; systemctl restart x-ui; systemctl is-active --quiet x-ui || die "x-ui service is not active after install."; log_ok "3x-ui is installed and active."; }
generate_uuid(){ [[ -r /proc/sys/kernel/random/uuid ]] && cat /proc/sys/kernel/random/uuid || uuidgen; }
generate_short_id(){ openssl rand -hex 8; }
generate_reality_keys(){ local x=""; command -v xray >/dev/null 2>&1 && x="$(command -v xray)"; [[ -z "$x" && -x /usr/local/x-ui/bin/xray ]] && x="/usr/local/x-ui/bin/xray"; [[ -n "$x" ]] || { log_warn "xray binary not found; cannot auto-generate REALITY keys."; NODE2_REALITY_PRIVATE_KEY=""; NODE2_REALITY_PUBLIC_KEY=""; return 1; }; local o; o="$("$x" x25519)"; NODE2_REALITY_PRIVATE_KEY="$(echo "$o" | sed -n 's/.*Private key: *//p' | head -n1)"; NODE2_REALITY_PUBLIC_KEY="$(echo "$o" | sed -n 's/.*Public key: *//p' | head -n1)"; [[ -n "$NODE2_REALITY_PRIVATE_KEY" && -n "$NODE2_REALITY_PUBLIC_KEY" ]] || { log_warn "Failed to parse xray x25519 output."; return 1; }; }

build_3xui_inbound_payload(){ local cj sj st sniff; cj="$(jq -cn --arg id "$NODE2_UUID" --arg flow "xtls-rprx-vision" --arg email "$NODE2_CLIENT_NAME" '{clients:[{id:$id,flow:$flow,email:$email,limitIp:0,totalGB:0,expiryTime:0,enable:true,tgId:"",subId:""}],decryption:"none",fallbacks:[]}')"; sj="$(jq -cn --arg dest "$NODE2_DEST" --arg key "$NODE2_REALITY_PRIVATE_KEY" --arg sid "$NODE2_SHORT_ID" --argjson sn "$(normalize_csv "$NODE2_SNI_LIST" | jq -R . | jq -s .)" '{network:"tcp",security:"reality",realitySettings:{show:false,dest:$dest,xver:0,serverNames:$sn,privateKey:$key,minClientVer:"",maxClientVer:"",maxTimeDiff:0,shortIds:[$sid]},tcpSettings:{acceptProxyProtocol:false,header:{type:"none"}}}')"; st="$(jq -c . <<<"$cj")"; sniff='{"enabled":true,"destOverride":["http","tls","quic"],"metadataOnly":false,"routeOnly":false}'; jq -cn --arg remark "vless-reality-${NODE2_CLIENT_NAME}" --arg port "$NODE2_INBOUND_PORT" --arg protocol "vless" --arg settings "$st" --arg streamSettings "$sj" --arg sniffing "$sniff" '{up:0,down:0,total:0,remark:$remark,enable:true,expiryTime:0,listen:"",port:($port|tonumber),protocol:$protocol,settings:$settings,streamSettings:$streamSettings,sniffing:$sniffing}'; }
login_3xui_api(){ local c="$1" b="$2" r=""; r="$(curl -ksS -c "$c" -X POST "${b}/login" -H "Content-Type: application/x-www-form-urlencoded" --data-urlencode "username=${NODE2_PANEL_USER}" --data-urlencode "password=${NODE2_PANEL_PASS}" || true)"; echo "$r" | grep -Eqi "success|true"; }
configure_3xui_inbound(){ NODE2_API_ATTEMPTED=1; local b="${NODE2_PANEL_SCHEME}://127.0.0.1:${NODE2_PANEL_PORT}" c p r; c="$(mktemp)"; p="$(build_3xui_inbound_payload)"; login_3xui_api "$c" "$b" || { log_warn "3x-ui API login failed at ${b}/login."; rm -f "$c"; return 1; }; r="$(curl -ksS -b "$c" -X POST "${b}/panel/api/inbounds/add" -H "Content-Type: application/json" -d "$p" || true)"; rm -f "$c"; echo "$r" | grep -Eqi "success|true" && { NODE2_AUTO_CONFIG_OK=1; log_ok "3x-ui inbound/client configured automatically via API."; return 0; }; log_warn "3x-ui API add inbound failed. Response: ${r}"; return 1; }
build_client_url(){ local s="$1"; echo "vless://${NODE2_UUID}@${NODE1_EXTERNAL_ADDRESS}:${NODE1_EXTERNAL_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${s}&fp=chrome&pbk=${NODE2_REALITY_PUBLIC_KEY}&sid=${NODE2_SHORT_ID}&type=tcp&headerType=none#${NODE2_CLIENT_NAME}"; }
print_node2_manual_fallback(){ local s="$1"; cat <<EOF

================ MANUAL 3x-ui SETUP REQUIRED ================
Open panel and create inbound with:
- Protocol: VLESS
- Port: ${NODE2_INBOUND_PORT}
- Transport: TCP
- Security: REALITY
- Flow: xtls-rprx-vision
- Dest/Target: ${NODE2_DEST}
- Server Names (SNI): ${NODE2_SNI_LIST}
- Short ID: ${NODE2_SHORT_ID}
- Private Key: ${NODE2_REALITY_PRIVATE_KEY}
- External Address: ${NODE1_EXTERNAL_ADDRESS}
- External Port: ${NODE1_EXTERNAL_PORT}
- Client Name: ${NODE2_CLIENT_NAME}
- Client UUID: ${NODE2_UUID}

Then verify these values:
- Public Key: ${NODE2_REALITY_PUBLIC_KEY}
- Flow: xtls-rprx-vision
- SNI(primary): ${s}
- Port: ${NODE2_INBOUND_PORT}
============================================================
EOF
}

configure_node2_flow(){ require_root; detect_os; install_3xui_mhsanaei "auto" || { local rc="$?"; [[ "$rc" -eq 2 ]] && return 0; return "$rc"; }; while true; do NODE2_PANEL_HOST="$(prompt_default "Panel domain (for output/info)" "${NODE2_PANEL_HOST:-panel.example.com}")"; validate_domain "$NODE2_PANEL_HOST" && break; log_warn "Invalid panel domain."; done; while true; do NODE2_PANEL_PORT="$(prompt_default "Panel port" "${NODE2_PANEL_PORT:-2053}")"; validate_port "$NODE2_PANEL_PORT" && break; log_warn "Port must be 1..65535."; done; while true; do NODE2_INBOUND_PORT="$(prompt_default "VLESS inbound port" "${NODE2_INBOUND_PORT}")"; validate_port "$NODE2_INBOUND_PORT" && break; log_warn "Port must be 1..65535."; done; while true; do NODE2_SNI_LIST="$(prompt_default "SNI list (comma-separated)" "${NODE2_SNI_LIST:-google.com,www.google.com}")"; validate_sni_csv "$NODE2_SNI_LIST" && break; log_warn "SNI list contains invalid domains."; done; NODE2_DEST="$(prompt_default "REALITY target/dest (host:port)" "${NODE2_DEST}")"; NODE2_SHORT_ID="$(prompt_default "Short ID (leave empty to generate)" "${NODE2_SHORT_ID:-}")"; [[ -z "$NODE2_SHORT_ID" ]] && NODE2_SHORT_ID="$(generate_short_id)" && log_ok "Generated shortId: ${NODE2_SHORT_ID}"; NODE2_CLIENT_NAME="$(prompt_default "Client name" "${NODE2_CLIENT_NAME}")"; load_state_if_exists; NODE1_EXTERNAL_ADDRESS="$(prompt_default "External address (NODE1 domain)" "${NODE1_EXTERNAL_ADDRESS:-${NODE1_DOMAIN:-node1.example.com}}")"; while true; do NODE1_EXTERNAL_PORT="$(prompt_default "External port (NODE1 port)" "${NODE1_EXTERNAL_PORT:-443}")"; validate_port "$NODE1_EXTERNAL_PORT" && break; log_warn "Port must be 1..65535."; done; NODE2_SUB_URI="$(prompt_default "Reverse proxy subscription URI" "${NODE2_SUB_URI}")"; NODE2_SUB_ROOT="$(prompt_default "Subscription root path (optional)" "${NODE2_SUB_ROOT}")"; NODE2_PANEL_USER="$(prompt_default "3x-ui admin username" "${NODE2_PANEL_USER}")"; NODE2_PANEL_PASS="$(prompt_secret "3x-ui admin password")"; [[ -n "$NODE2_PANEL_PASS" ]] || die "3x-ui admin password cannot be empty."; NODE2_UUID="$(generate_uuid)"; log_ok "Generated client UUID: ${NODE2_UUID}"; generate_reality_keys || log_warn "REALITY keys were not generated automatically. API setup may fail."; NODE2_PRIMARY_SNI="$(normalize_csv "$NODE2_SNI_LIST" | head -n1)"; [[ -n "$NODE2_PRIMARY_SNI" ]] || die "No valid SNI provided."; if [[ -z "$NODE2_REALITY_PRIVATE_KEY" || -z "$NODE2_REALITY_PUBLIC_KEY" ]]; then NODE2_AUTO_CONFIG_OK=0; NODE2_API_ATTEMPTED=0; log_warn "Skipping API auto-config because REALITY keys are missing."; else configure_3xui_inbound || true; fi; NODE2_CLIENT_URL="$(build_client_url "$NODE2_PRIMARY_SNI")"; local sub_port="${NODE1_SUB_PORT:-2096}"; NODE2_SUBSCRIPTION_URL="https://${NODE1_EXTERNAL_ADDRESS}:${sub_port}${NODE2_SUB_URI}"; [[ "$NODE2_AUTO_CONFIG_OK" -eq 1 ]] || print_node2_manual_fallback "$NODE2_PRIMARY_SNI"; NODE2_DONE=1; log_ok "NODE2 setup finished."; }

run_remote_node2_setup(){ local host port user auth; host="$(prompt_default "NODE2 host/IP for SSH" "")"; port="$(prompt_default "SSH port" "22")"; user="$(prompt_default "SSH user" "root")"; while true; do auth="$(prompt_default "Auth mode (key/password)" "key")"; auth="${auth,,}"; [[ "$auth" == "key" || "$auth" == "password" ]] && break; log_warn "Auth mode must be key or password."; done; validate_port "$port" || die "Invalid SSH port."; validate_host "$host" || die "Invalid SSH host."; local ssh_cmd=(ssh -p "$port" -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new "${user}@${host}" "bash -s -- --role NODE2"); local scp_cmd=(scp -P "$port" -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new "$SCRIPT_PATH" "${user}@${host}:/tmp/${SCRIPT_NAME}"); local run_cmd=(ssh -p "$port" -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new "${user}@${host}" "bash /tmp/${SCRIPT_NAME} --role NODE2"); if [[ "$auth" == "password" ]]; then install_packages_if_missing sshpass; local pw; pw="$(prompt_secret "SSH password for ${user}@${host}")"; [[ -n "$pw" ]] || die "Password cannot be empty."; sshpass -p "$pw" "${ssh_cmd[@]}" <"$SCRIPT_PATH" && { log_ok "Remote NODE2 setup completed using direct SSH stdin execution."; return 0; }; log_warn "Direct SSH execution failed, trying scp fallback..."; sshpass -p "$pw" "${scp_cmd[@]}" && sshpass -p "$pw" "${run_cmd[@]}" && { log_ok "Remote NODE2 setup completed using scp fallback."; return 0; }; else "${ssh_cmd[@]}" <"$SCRIPT_PATH" && { log_ok "Remote NODE2 setup completed using direct SSH stdin execution."; return 0; }; log_warn "Direct SSH execution failed, trying scp fallback..."; "${scp_cmd[@]}" && "${run_cmd[@]}" && { log_ok "Remote NODE2 setup completed using scp fallback."; return 0; }; fi; log_error "Remote NODE2 setup failed."; log_warn "Run manually on NODE2:"; log_warn "  sudo bash /path/to/${SCRIPT_NAME} --role NODE2"; log_warn "Or copy this script and run:"; log_warn "  scp ${SCRIPT_PATH} ${user}@${host}:/tmp/${SCRIPT_NAME}"; log_warn "  ssh -p ${port} ${user}@${host} 'sudo bash /tmp/${SCRIPT_NAME} --role NODE2'"; return 1; }

print_summary(){ echo; echo "==================== DEPLOY SUMMARY ===================="; if [[ "$NODE1_DONE" -eq 1 ]]; then echo "NODE1: OK"; echo "  Domain: ${NODE1_DOMAIN}"; echo "  Bridge: 443 -> ${NODE2_BACKEND_IP}:${NODE2_BACKEND_PORT} (allowed SNI only)"; echo "  Subscription enabled: ${NODE1_SUBSCRIPTION_ENABLED}"; [[ "$NODE1_SUBSCRIPTION_ENABLED" == "yes" ]] && echo "  Subscription URL base: https://${NODE1_DOMAIN}:${NODE1_SUB_PORT}/"; echo "  Stream log: /var/log/nginx/stream-access.log"; echo "  Backups: ${BACKUP_ROOT}"; else echo "NODE1: SKIPPED/NOT RUN"; fi; if [[ "$NODE2_DONE" -eq 1 ]]; then echo "NODE2: OK"; echo "  Panel: ${NODE2_PANEL_HOST}:${NODE2_PANEL_PORT}"; echo "  Auto-config via API: $([[ "$NODE2_AUTO_CONFIG_OK" -eq 1 ]] && echo "YES" || echo "NO (manual fallback shown)")"; echo "  Client URL: ${NODE2_CLIENT_URL}"; echo "  Subscription URL: ${NODE2_SUBSCRIPTION_URL}"; echo "  REALITY public key: ${NODE2_REALITY_PUBLIC_KEY:-N/A}"; echo "  shortId: ${NODE2_SHORT_ID}"; echo "  flow: xtls-rprx-vision"; echo "  sni: ${NODE2_PRIMARY_SNI}"; echo "  port: ${NODE2_INBOUND_PORT}"; else echo "NODE2: SKIPPED/NOT RUN"; fi; echo "========================================================"; }

parse_args(){ while (($#)); do case "$1" in --role) shift; ROLE_ARG="${1:-}" ;; -h|--help) cat <<EOF
Usage: bash ${SCRIPT_NAME} [--role NODE1|NODE2|ALL]
If --role is omitted, script runs in interactive mode.
EOF
exit 0 ;; *) die "Unknown argument: $1" ;; esac; shift || true; done; }

choose_role_interactive(){
  local role=""
  while true; do
    echo "Select role to configure:" >&2
    echo "1) NODE1 (frontend / nginx bridge / subscription proxy)" >&2
    echo "2) NODE2 (backend / 3x-ui / reality inbound)" >&2
    echo "3) ALL (configure NODE1 first, then NODE2)" >&2
    read -r -p "Role [3]: " role || true
    case "$role" in
      1) role="NODE1" ;;
      2) role="NODE2" ;;
      3|"") role="ALL" ;;
    esac
    role="${role^^}"
    if [[ "$role" == "NODE1" || "$role" == "NODE2" || "$role" == "ALL" ]]; then
      printf "%s" "$role"
      return 0
    fi
    log_warn "Invalid role. Use NODE1, NODE2, or ALL."
  done
}

main(){ parse_args "$@"; local role="${ROLE_ARG^^}"; [[ -z "$role" ]] && role="$(choose_role_interactive)"; case "$role" in NODE1) configure_node1_flow ;; NODE2) configure_node2_flow ;; ALL) configure_node1_flow; if prompt_confirm "Configure second (NODE2) node automatically over SSH?" "yes"; then run_remote_node2_setup || true; else log_warn "Skipping remote NODE2 setup. Run this script on NODE2 with --role NODE2."; fi ;; *) die "Unsupported role: ${role}" ;; esac; print_summary; }

main "$@"