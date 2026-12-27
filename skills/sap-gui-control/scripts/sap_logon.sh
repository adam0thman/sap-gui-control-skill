#!/bin/bash
# Open a logged-on SAP GUI for Java session from creds, nothing typed on screen.
#
#   creds exec --as <user> --client <nnn> <id> -- bash sap_logon.sh [--dry-run] [--allow-prod]
#
# Starts a NEW SAPGUI process and prints its pid. Drive that session with
# SAP_PID=<pid> ax_okcode.swift ..., so other open SAP windows are left alone.
#
# The password is in this process's ARGUMENTS while the window is open. Never list
# them (`ps -ef`, `ps aux`, `pgrep -fl`); use `pgrep -x SAPGUI` or the pid.
set -euo pipefail

DRY=0; ALLOW_PROD=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY=1 ;;
    --allow-prod) ALLOW_PROD=1 ;;
    *) echo "usage: sap_logon.sh [--dry-run] [--allow-prod]"; exit 2 ;;
  esac
done

for v in CREDS_HOST CREDS_SYSNR CREDS_CLIENT CREDS_USER CREDS_PASSWORD; do
  [ -n "${!v:-}" ] || { echo "FAIL: $v is not set. Run this through creds exec --as/--client."; exit 2; }
done

ENV_LC=$(printf '%s' "${CREDS_ENV:-}" | tr '[:upper:]' '[:lower:]')
if [ "$ENV_LC" = "prd" ] && [ "$ALLOW_PROD" = 0 ]; then
  echo "REFUSED: ${CREDS_SID:-?} is production (CREDS_ENV=prd). Confirm with the user, then pass --allow-prod."
  exit 4
fi

# SAP GUI splits conn= on '&' and does not URL-decode, so '&' cannot be carried and
# encoding it only sends a wrong password (which counts towards the user lock).
case "$CREDS_PASSWORD" in
  *"&"*) echo "FAIL: password contains '&', which a connection string cannot carry. Use channel 6 logon."; exit 5 ;;
esac

PORT="32$(printf '%02d' "$((10#$CREDS_SYSNR))")"
ROUTER="${CREDS_ROUTER:-}"; ROUTER="${ROUTER%/}"; ROUTER="${ROUTER%/H}"
CONN="conn=$ROUTER/H/$CREDS_HOST/S/$PORT&clnt=$CREDS_CLIENT&user=$CREDS_USER"
TAIL="&lang=${CREDS_LANG:-EN}&systemName=${CREDS_SID:-SAP}"

if [ "$DRY" = 1 ]; then
  echo "$CONN&pass=***$TAIL" | sed -E 's#/(W|P)/[^/]*#/\1/***#g'
  exit 0
fi

# A dead tunnel looks like a logon problem (window closes, or "partner not reached").
if [ -z "$ROUTER" ] && ! nc -z -G 5 "$CREDS_HOST" "$PORT" 2>/dev/null; then
  echo "FAIL: $CREDS_HOST:$PORT not reachable. Check VPN/tunnel, not the password."; exit 3
fi

if [ -z "${SAPGUI_APP:-}" ]; then
  for bin in "/Applications/SAP Clients"/SAPGUI*/SAPGUI*.app/Contents/MacOS/SAPGUI; do
    [ -x "$bin" ] && SAPGUI_APP="$bin"      # last match = newest version
  done
fi
[ -x "${SAPGUI_APP:-}" ] || { echo "FAIL: SAP GUI for Java not found; set SAPGUI_APP."; exit 3; }

if [ -d "$HOME/.sap/sec" ]; then export SECUDIR="${SECUDIR:-$HOME/.sap/sec}"; fi
if [ -f "$HOME/.sap/libsapcrypto.dylib" ]; then export SNC_LIB="${SNC_LIB:-$HOME/.sap/libsapcrypto.dylib}"; fi

nohup "$SAPGUI_APP" "$CONN&pass=$CREDS_PASSWORD$TAIL" >/dev/null 2>&1 &
echo "started SAP_PID=$! (${CREDS_SID:-?} client $CREDS_CLIENT user $CREDS_USER)"
echo "not proof of logon: check the screen with ax_okcode.swift probe, then TH_USER_LIST over RFC"
