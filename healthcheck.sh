#!/bin/sh
# HMDM health check for the Docker HEALTHCHECK and Kubernetes probes.
#
# Exits 0 when the Tomcat HTTP(S) connector is reachable and HMDM answers with
# a successful HTTP status; non-zero otherwise. Uses HTTP (8080) or HTTPS
# (8443) according to PROTOCOL. An optional first argument overrides the port.
set -eu

PROTO="${PROTOCOL:-https}"
PORT="${1:-}"

if [ -z "$PORT" ]; then
    case "$PROTO" in
        https) PORT=8443 ;;
        http)  PORT=8080 ;;
        *)     PORT=8080 ;;
    esac
fi

URL="${PROTO}://127.0.0.1:${PORT}/"

WGET_ARGS="-q -O /dev/null -T 5 -t 1"
if [ "$PROTO" = https ]; then
    # The certificate is issued for BASE_DOMAIN, not 127.0.0.1, so skip
    # hostname verification for the local health check.
    WGET_ARGS="$WGET_ARGS --no-check-certificate"
fi

# wget returns 0 only for a successful response (2xx/3xx); 4xx/5xx and
# connection failures return non-zero, which is what the probe wants.
# shellcheck disable=SC2086
wget $WGET_ARGS "$URL"
