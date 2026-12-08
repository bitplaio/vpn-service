#!/usr/bin/env bash
# Split tunneling on the Mac. Entirely client side: the VPN server is not touched.
#
# Through the VPN:
#   - SSH servers: every HostName from ~/.ssh/config goes into the WireGuard app's
#     AllowedIPs, together with the VPN's own subnets (DNS 10.2.0.100, other peers).
#   - Listed domains: browsers ask a PAC file, which sends them to a local SOCKS
#     proxy (`ssh -D` to the VPN server), so dev servers and the vault still see the
#     VPN's IP. Matching is by name and covers subdomains; Cloudflare IPs never
#     appear anywhere.
# Everything else goes direct.
#
# Usage:
#   scripts/split-tunnel.sh allowedips         # line for WireGuard → Edit → AllowedIPs
#   scripts/split-tunnel.sh list               # domains that go via the VPN
#   scripts/split-tunnel.sh add <domain>...    # example.com, *.example.com, *example.com or a URL
#   scripts/split-tunnel.sh remove <domain>...
#   scripts/split-tunnel.sh install            # launchd agent + system PAC URL
#   scripts/split-tunnel.sh uninstall          # undo install (the domain list is kept)
#   scripts/split-tunnel.sh status             # check every piece end to end
#
# The domain list lives in ~/.config/vpn-split/domains.txt, outside the repo:
# the repo is public. Overridable: SPLIT_SSH_HOST (vpn), SPLIT_SOCKS_PORT (1080),
# SPLIT_PAC_PORT (1081).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(dirname "$HERE")"

LABEL="cc.halobolan.split-proxy"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
SUPPORT_DIR="$HOME/Library/Application Support/vpn-split"
LOG_DIR="$HOME/Library/Logs/vpn-split"
DOMAINS_FILE="${SPLIT_DOMAINS_FILE:-$HOME/.config/vpn-split/domains.txt}"
STATE_FILE="$SUPPORT_DIR/proxy-state.before"

SSH_HOST="${SPLIT_SSH_HOST:-vpn}"
SOCKS_PORT="${SPLIT_SOCKS_PORT:-1080}"
PAC_PORT="${SPLIT_PAC_PORT:-1081}"
PAC_URL="http://127.0.0.1:$PAC_PORT/proxy.pac"

# Same rule as split-proxy.py: entries end up inside JavaScript, so only plain hostnames.
DOMAIN_RE='^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$'

die()  { echo "error: $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "нужна утилита $1"; }
usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 2; }

trim() { local s="$1"; s="${s#"${s%%[![:space:]]*}"}"; printf '%s' "${s%"${s##*[![:space:]]}"}"; }

env_get() {  # value of KEY from the repo .env, empty if absent (reads one key only)
  [[ -f "$REPO/.env" ]] || return 0
  sed -n "s/^$1=//p" "$REPO/.env" | tail -1 | tr -d "\"'"
}

# 'https://Dev.Example.com/x', '*.example.com', 'example.com.' -> 'dev.example.com' / 'example.com'
normalize() {
  local d
  d="$(trim "$1" | tr '[:upper:]' '[:lower:]')"
  d="${d#*://}"; d="${d%%/*}"; d="${d%%:*}"; d="${d%.}"
  d="${d#\*}"; d="${d#.}"   # '*.x', '*x', '.x' all mean "x and its subdomains"
  [[ ${#d} -le 253 && "$d" =~ $DOMAIN_RE ]] || return 1
  printf '%s\n' "$d"
}

vault_host() {  # Vaultwarden's public name, from DOMAIN= in compose: never hardcoded
  grep -m1 -oE 'DOMAIN=https?://[^"[:space:]]+' "$REPO/docker-compose.yml" 2>/dev/null \
    | sed -E 's#^DOMAIN=https?://##; s#/.*##' || true
}

ensure_domains_file() {
  [[ -f "$DOMAINS_FILE" ]] && return 0
  mkdir -p "$(dirname "$DOMAINS_FILE")"
  local vault
  vault="$(vault_host)"
  {
    echo "# Domains reached through the VPN: browser -> PAC -> SOCKS (ssh -D) -> VPN server's IP."
    echo "# One per line, each also covers its subdomains. Manage: scripts/split-tunnel.sh add|remove"
    if [[ -n "$vault" ]]; then
      echo "$vault  # Vaultwarden: the Cloudflare WAF admits only the VPN's IP"
    fi
  } > "$DOMAINS_FILE"
  chmod 600 "$DOMAINS_FILE"
}

domains() {  # normalized entries, one per line
  [[ -f "$DOMAINS_FILE" ]] || return 0
  local line entry d
  while IFS= read -r line || [[ -n "$line" ]]; do
    entry="$(trim "${line%%#*}")"
    [[ -n "$entry" ]] || continue
    if d="$(normalize "$entry")"; then echo "$d"; else echo "warn: пропускаю строку: $entry" >&2; fi
  done < "$DOMAINS_FILE" | sort -u
}

hardware_services() {  # network services bound to a device; skips VPN services (WireGuard, Tailscale)
  networksetup -listnetworkserviceorder | awk '
    /^\(([0-9]+|\*)\) / { sub(/^\(([0-9]+|\*)\) /, ""); sub(/^\*/, ""); name = $0; next }
    /^\(Hardware Port:/ { if ($0 !~ /Device: \)$/) print name }'
}

proxy_url()     { networksetup -getautoproxyurl "$1" | sed -n 's/^URL: //p'; }
proxy_enabled() { networksetup -getautoproxyurl "$1" | sed -n 's/^Enabled: //p'; }

ssh_host_ip() { ssh -G "$1" 2>/dev/null | awk '$1 == "hostname" { print $2; exit }'; }

wg_iface() {  # the utun that carries the VPN's tunnel address (Tailscale has its own utun)
  local prefix
  prefix="$(env_get INTERNAL_SUBNET)"; prefix="${prefix:-10.13.13.0}"; prefix="${prefix%.*}."
  ifconfig | awk -v p="$prefix" '/^[a-z0-9]+: /{ i = $1; sub(/:$/, "", i) }
    $1 == "inet" && index($2, p) == 1 { print i; exit }'
}

route_iface() { route -n get "$1" 2>/dev/null | awk '/interface:/ { print $2 }'; }

port_busy() { lsof -nP -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1; }

ssh_targets() {  # "alias=address" for every concrete Host in ~/.ssh/config, plus $SSH_HOST
  local cfg="$HOME/.ssh/config" alias host ips ip
  [[ -f "$cfg" ]] || die "нет $cfg"
  need dig
  # ssh -G resolves each alias the way ssh itself would (Include, Match, defaults).
  { awk 'tolower($1) == "host" { for (i = 2; i <= NF; i++) print $i }' "$cfg"; echo "$SSH_HOST"; } \
    | grep -v '[*?!]' | sort -u | while IFS= read -r alias; do
      host="$(ssh_host_ip "$alias")"
      [[ -n "$host" ]] || continue
      if [[ "$host" =~ ^[0-9]+(\.[0-9]+){3}$ || "$host" == *:* ]]; then
        echo "$alias=$host"
        continue
      fi
      ips="$(dig +short A "$host" | grep -E '^[0-9]+(\.[0-9]+){3}$' || true)"
      if [[ -z "$ips" ]]; then echo "warn: $alias ($host) не резолвится, пропущен" >&2; continue; fi
      while IFS= read -r ip; do echo "$alias=$ip"; done <<< "$ips"
    done
}

cmd_allowedips() {
  local tunnel_net docker_net targets
  tunnel_net="$(env_get INTERNAL_SUBNET)"; tunnel_net="${tunnel_net:-10.13.13.0}/24"
  docker_net="$(awk '$1 == "-" && $2 == "subnet:" { print $3; exit }' "$REPO/docker-compose.yml")"
  [[ -n "$docker_net" ]] || die "не нашёл subnet vpn-net в docker-compose.yml"
  targets="$(ssh_targets)"
  # shellcheck disable=SC2086  # one alias=ip per word is intended
  /usr/bin/python3 - "$tunnel_net" "$docker_net" $targets <<'PY'
import ipaddress, sys
nets = [ipaddress.ip_network(n, strict=False) for n in sys.argv[1:3]]
hosts, notes = [], []
for item in sys.argv[3:]:
    alias, _, addr = item.partition("=")
    ip = ipaddress.ip_address(addr)
    if ip.version != 4:
        notes.append(f"{alias}: IPv6 {addr} пропущен (туннель только IPv4)")
    elif any(ip in n for n in nets):
        pass                                   # already covered by a VPN subnet
    elif not ip.is_global:
        notes.append(f"{alias}: {addr} локальный адрес, не через VPN")
    else:
        hosts.append(ipaddress.ip_network(f"{ip}/32"))
hosts = list(ipaddress.collapse_addresses(hosts))
for n in notes:
    print("note: " + n, file=sys.stderr)
print(f"{len(hosts)} SSH-адресов + подсети VPN {nets[0]}, {nets[1]}", file=sys.stderr)
print("AllowedIPs = " + ", ".join(str(n) for n in nets + hosts))
PY
}

cmd_list() {
  ensure_domains_file
  local list
  list="$(domains)"
  if [[ -n "$list" ]]; then echo "$list"; else echo "(пусто) $DOMAINS_FILE"; fi
}

# Browsers re-read the PAC when the proxy configuration changes, so after an edit
# the URL is re-set with a fresh ?v= on every service that uses our PAC.
nudge_browsers() {
  if [[ ! -f "$PLIST" ]]; then
    echo "агент не установлен: список заработает после install"
    return 0
  fi
  local svc n=0
  while IFS= read -r svc; do
    [[ "$(proxy_enabled "$svc")" == Yes && "$(proxy_url "$svc")" == "$PAC_URL"* ]] || continue
    networksetup -setautoproxyurl "$svc" "$PAC_URL?v=$(date +%s)"
    n=$((n + 1))
  done < <(hardware_services)
  echo "PAC перечитан ($n сетевых сервисов). Если браузер не подхватил, перезапустите его."
}

cmd_add() {
  [[ $# -ge 1 ]] || usage
  ensure_domains_file
  local raw d current
  for raw in "$@"; do
    d="$(normalize "$raw")" || die "не похоже на домен: $raw"
    current="$(domains)"
    if grep -qxF "$d" <<< "$current"; then
      echo "уже в списке: $d"
    else
      echo "$d" >> "$DOMAINS_FILE"
      echo "добавлен: $d (и его поддомены)"
    fi
  done
  nudge_browsers
}

cmd_remove() {
  [[ $# -ge 1 ]] || usage
  [[ -f "$DOMAINS_FILE" ]] || die "списка ещё нет: $DOMAINS_FILE"
  local raw d tmp line entry found
  for raw in "$@"; do
    d="$(normalize "$raw")" || die "не похоже на домен: $raw"
    found=0
    tmp="$(mktemp "$DOMAINS_FILE.XXXXXX")"
    while IFS= read -r line || [[ -n "$line" ]]; do
      entry="$(trim "${line%%#*}")"
      if [[ -n "$entry" && "$(normalize "$entry" 2>/dev/null || true)" == "$d" ]]; then
        found=1
        continue
      fi
      printf '%s\n' "$line"
    done < "$DOMAINS_FILE" > "$tmp"
    mv "$tmp" "$DOMAINS_FILE"
    if (( found )); then echo "удалён: $d"; else echo "не было в списке: $d"; fi
    if [[ "$d" == "$(vault_host)" ]]; then
      echo "ВНИМАНИЕ: $d закрыт WAF-правилом «только с IP VPN», Bitwarden на этом Mac получит 403"
    fi
  done
  nudge_browsers
}

save_proxy_state() {  # once: the state from before the FIRST install is what uninstall restores
  [[ -f "$STATE_FILE" ]] && return 0
  local svc
  while IFS= read -r svc; do
    printf '%s\t%s\t%s\n' "$svc" "$(proxy_enabled "$svc")" "$(proxy_url "$svc")"
  done < <(hardware_services) > "$STATE_FILE"
}

restore_proxy_state() {
  local svc enabled url
  if [[ -f "$STATE_FILE" ]]; then
    while IFS=$'\t' read -r svc enabled url; do
      if [[ "$enabled" == Yes && "$url" != "(null)" && "$url" != "$PAC_URL"* ]]; then
        networksetup -setautoproxyurl "$svc" "$url"
      else
        networksetup -setautoproxystate "$svc" off
      fi
    done < "$STATE_FILE"
    rm -f "$STATE_FILE"
  fi
  # services that appeared after install but still point at our PAC
  while IFS= read -r svc; do
    if [[ "$(proxy_url "$svc")" == "$PAC_URL"* ]]; then networksetup -setautoproxystate "$svc" off; fi
  done < <(hardware_services)
}

cmd_install() {
  [[ "$(uname)" == Darwin ]] || die "только для macOS"
  need networksetup; need launchctl; need curl; need lsof
  [[ -x /usr/bin/python3 ]] || die "нет /usr/bin/python3 (xcode-select --install)"
  [[ -n "$(ssh_host_ip "$SSH_HOST")" ]] || die "ssh не знает хост $SSH_HOST"

  ensure_domains_file
  mkdir -p "$SUPPORT_DIR" "$LOG_DIR" "$(dirname "$PLIST")"

  # Reinstall: stop the running copy first so its ports are free for the check below.
  launchctl bootout "gui/$UID/$LABEL" 2>/dev/null || true
  sleep 1
  ! port_busy "$PAC_PORT"   || die "порт $PAC_PORT занят (SPLIT_PAC_PORT)"
  ! port_busy "$SOCKS_PORT" || die "порт $SOCKS_PORT занят (SPLIT_SOCKS_PORT)"

  # A copy, not a symlink: launchd may not exec anything under ~/Documents (TCC).
  rm -f "$SUPPORT_DIR/split-proxy.py"
  install -m 755 "$HERE/split-proxy.py" "$SUPPORT_DIR/split-proxy.py"
  sed -e "s#__SCRIPT__#$SUPPORT_DIR/split-proxy.py#" \
      -e "s#__SSH_HOST__#$SSH_HOST#" \
      -e "s#__SOCKS_PORT__#$SOCKS_PORT#" \
      -e "s#__PAC_PORT__#$PAC_PORT#" \
      -e "s#__DOMAINS_FILE__#$DOMAINS_FILE#" \
      -e "s#__LOGDIR__#$LOG_DIR#" \
      "$HERE/$LABEL.plist" > "$PLIST"
  plutil -lint "$PLIST" >/dev/null

  launchctl bootstrap "gui/$UID" "$PLIST"
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    curl -fsS -o /dev/null --max-time 2 "$PAC_URL" 2>/dev/null && break
    sleep 0.5
  done
  curl -fsS -o /dev/null --max-time 2 "$PAC_URL" || die "агент не отдаёт PAC, см. $LOG_DIR/agent.err"
  echo "агент запущен: PAC $PAC_URL, SOCKS 127.0.0.1:$SOCKS_PORT -> ssh $SSH_HOST"

  save_proxy_state
  local svc
  while IFS= read -r svc; do
    networksetup -setautoproxyurl "$svc" "$PAC_URL"
    echo "  автонастройка прокси -> $svc"
  done < <(hardware_services)
  echo "готово. Дальше: AllowedIPs из «$0 allowedips» в приложении WireGuard, затем «$0 status»"
}

cmd_uninstall() {
  need networksetup; need launchctl
  restore_proxy_state
  launchctl bootout "gui/$UID/$LABEL" 2>/dev/null || true
  rm -f "$PLIST" "$SUPPORT_DIR/split-proxy.py"
  rmdir "$SUPPORT_DIR" 2>/dev/null || true
  echo "агент удалён, системный прокси возвращён как был. Список доменов оставлен: $DOMAINS_FILE"
  echo "Для полного туннеля верните в WireGuard: AllowedIPs = 0.0.0.0/0, ::/0"
}

cmd_status() {
  need curl
  local server_ip wg via svc pac n_dom socks_ip direct_ip bad=0 t alias ip
  local -a off_tunnel=()
  server_ip="$(ssh_host_ip "$SSH_HOST")"
  wg="$(wg_iface)"

  echo "== агент"
  launchctl print "gui/$UID/$LABEL" 2>/dev/null | grep -E '^\s+(state|pid) =' || { echo "  не загружен (install)"; bad=1; }

  echo "== PAC $PAC_URL"
  n_dom="$(domains | wc -l | tr -d ' ')"
  if pac="$(curl -fsS --max-time 3 "$PAC_URL" 2>/dev/null)" && [[ "$pac" == *FindProxyForURL* ]]; then
    echo "  отдаётся, доменов в списке: $n_dom"
  else
    echo "  НЕ отдаётся (см. $LOG_DIR/agent.err)"; bad=1
  fi
  while IFS= read -r svc; do
    printf '  %-20s %s (%s)\n' "$svc" "$(proxy_url "$svc")" "$(proxy_enabled "$svc")"
  done < <(hardware_services)

  echo "== WireGuard"
  if [[ -z "$wg" ]]; then
    echo "  туннель не поднят"; bad=1
  else
    via="$(route_iface default)"
    if [[ "$via" == "$wg" ]]; then
      echo "  ПОЛНЫЙ туннель: default route через $wg (AllowedIPs ещё не заменены)"; bad=1
    else
      echo "  split: default route через ${via:-?}, VPN на $wg"
    fi
    [[ "$(route_iface "$server_ip")" == "$wg" ]] \
      && echo "  сервер VPN ($SSH_HOST) идёт через туннель" \
      || { echo "  сервер VPN НЕ через туннель: ssh -D не поднимется, добавьте его в AllowedIPs"; bad=1; }
    while IFS= read -r t; do
      alias="${t%%=*}"; ip="${t#*=}"
      [[ "$ip" == *:* ]] && continue
      /usr/bin/python3 -c 'import ipaddress,sys; sys.exit(0 if ipaddress.ip_address(sys.argv[1]).is_global else 1)' "$ip" || continue
      [[ "$(route_iface "$ip")" == "$wg" ]] || off_tunnel+=("$alias")
    done < <(ssh_targets 2>/dev/null)
    if (( ${#off_tunnel[@]} )); then
      echo "  SSH мимо туннеля: ${off_tunnel[*]} (обновите AllowedIPs: $0 allowedips)"; bad=1
    else
      echo "  все SSH-серверы из ~/.ssh/config идут через туннель"
    fi
    echo "  DNS: $(scutil --dns | awk '/nameserver\[0\]/ { print $3; exit }')"
  fi

  # IPs are compared, not printed: the direct one is the user's home address.
  echo "== выход в интернет"
  socks_ip="$(curl -fsS --max-time 8 --socks5-hostname "127.0.0.1:$SOCKS_PORT" https://api.ipify.org 2>/dev/null || true)"
  direct_ip="$(curl -fsS --max-time 8 https://api.ipify.org 2>/dev/null || true)"
  if [[ "$socks_ip" == "$server_ip" ]]; then
    echo "  домены из списка: выходят с IP сервера VPN"
  else
    echo "  домены из списка: SOCKS не работает (${socks_ip:+чужой IP}${socks_ip:-нет ответа})"; bad=1
  fi
  if [[ -z "$direct_ip" ]]; then
    echo "  остальное: нет ответа"; bad=1
  elif [[ "$direct_ip" == "$server_ip" ]]; then
    echo "  остальное: тоже через VPN (полный туннель)"; bad=1
  else
    echo "  остальное: напрямую, не через VPN"
  fi

  (( bad )) && { echo "== есть проблемы, см. выше"; return 1; }
  echo "== всё работает"
}

case "${1:-}" in
  allowedips) cmd_allowedips ;;
  list)       cmd_list ;;
  add)        shift; cmd_add "$@" ;;
  remove)     shift; cmd_remove "$@" ;;
  install)    cmd_install ;;
  uninstall)  cmd_uninstall ;;
  status)     cmd_status ;;
  -h|--help|help) usage ;;
  *) usage ;;
esac
