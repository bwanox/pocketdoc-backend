#!/usr/bin/env bash
# Strict loopback base-URL guard, sourced by the smoke workflow and its tests.
# Accepts only http://127.0.0.1:<port> or http://localhost:<port> with a
# numeric 1-65535 port and no userinfo, path, query or fragment.

validate_loopback_base_url() {
  local url="${1:-}" rest hostport host port
  case "$url" in
    ''|*[[:space:]]*|*'@'*|*'?'*|*'#'*) return 1 ;;
  esac
  case "$url" in
    http://*) rest="${url#http://}" ;;
    *) return 1 ;;
  esac
  case "$rest" in
    */*) return 1 ;;
  esac
  hostport="$rest"
  case "$hostport" in
    *:*) host="${hostport%%:*}"; port="${hostport##*:}" ;;
    *) return 1 ;;
  esac
  case "$host" in
    127.0.0.1|localhost) ;;
    *) return 1 ;;
  esac
  case "$port" in
    ''|*[!0-9]*|0*) return 1 ;;
  esac
  [ "${#port}" -le 5 ] || return 1
  [ "$port" -le 65535 ] || return 1
  return 0
}
