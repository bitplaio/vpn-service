#!/usr/bin/env bash
# Manage guest-proxy credentials on the server. Run ON the server:
#   scripts/proxy-access.sh create   # new random login/password → secrets/proxy-users
#   scripts/proxy-access.sh show     # print ip:port + login/password (terminal only!)
#   scripts/proxy-access.sh revoke   # wipe credentials and stop the proxy container
#
# Nothing here is echoed by Claude; `show` is for the operator's own terminal.
set -euo pipefail

usage() {
  sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'
  exit 1
}

[ $# -eq 1 ] || usage

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
SECRETS_DIR="$REPO_DIR/secrets"
USERS_FILE="$SECRETS_DIR/proxy-users"
# uid the container runs as (USER 10001:10001 in the image) — it must be able to read the file
PROXY_UID=10001

for tool in openssl docker awk; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing tool: $tool" >&2; exit 1; }
done

env_value() {
  # env_value VAR DEFAULT — read VAR from .env without sourcing it
  local v
  v="$(grep -E "^$1=" "$REPO_DIR/.env" 2>/dev/null | tail -n1 | cut -d= -f2- || true)"
  echo "${v:-$2}"
}

compose() { docker compose --project-directory "$REPO_DIR" --profile proxy "$@"; }

case "$1" in
  create)
    if [ -s "$USERS_FILE" ]; then
      echo "credentials already exist: $USERS_FILE — run 'revoke' first" >&2
      exit 1
    fi
    umask 077
    mkdir -p "$SECRETS_DIR"
    login="guest-$(openssl rand -hex 3)"
    # base64 minus the URL-hostile chars; never contains ':' or '$' (both special for 3proxy)
    password="$(openssl rand -base64 36 | tr -d '/+=' | cut -c1-28)"
    printf '%s:CL:%s\n' "$login" "$password" > "$USERS_FILE"
    chown "$PROXY_UID:$PROXY_UID" "$USERS_FILE"
    chmod 400 "$USERS_FILE"
    echo "created $USERS_FILE (login $login). Start/reload the proxy, then run: $0 show"
    ;;
  show)
    [ -s "$USERS_FILE" ] || { echo "no credentials — run: $0 create" >&2; exit 1; }
    ip="$(hostname -I | awk '{print $1}')"
    socks_port="$(env_value PROXY_SOCKS_PORT 1080)"
    http_port="$(env_value PROXY_HTTP_PORT 3128)"
    IFS=: read -r login _ password < "$USERS_FILE"
    cat <<OUT
SOCKS5:  $ip:$socks_port
HTTP:    $ip:$http_port
login:   $login
password: $password

socks5://$login:$password@$ip:$socks_port
http://$login:$password@$ip:$http_port
OUT
    ;;
  revoke)
    compose stop proxy 2>/dev/null || true
    compose rm -f proxy 2>/dev/null || true
    if [ -f "$USERS_FILE" ]; then
      ts="$(date -u +%Y%m%dT%H%M%SZ)"
      # keep a root-only copy for the audit trail, then remove the live file
      mv "$USERS_FILE" "$USERS_FILE.revoked.$ts"
      chown root:root "$USERS_FILE.revoked.$ts"
      chmod 400 "$USERS_FILE.revoked.$ts"
      echo "credentials revoked (archived as proxy-users.revoked.$ts), proxy container removed"
    else
      echo "no live credentials; proxy container removed"
    fi
    ;;
  *) usage ;;
esac
