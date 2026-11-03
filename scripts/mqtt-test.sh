#!/usr/bin/env bash
# Prove the MQTT broker accepts a client certificate - and rejects a client
# without one.
#
#   ./scripts/mqtt-test.sh --certs ~/device-certs
#
# Runs two checks:
#   1. round trip  - subscribe, publish with the client certificate, and confirm
#                    the exact message comes back. Publishing alone is weak
#                    evidence; the round trip proves the broker really accepted
#                    and routed it.
#   2. negative    - the same publish WITHOUT a certificate must fail. If this
#                    one succeeds, the broker is open to the internet no matter
#                    what mosquitto.conf says.
#
# Uses mosquitto_pub/mosquitto_sub if installed, otherwise the same tools out of
# the eclipse-mosquitto image, so it needs nothing on the host but Docker.
#
# Publishes to test/<certificate CN>/ only - never to a real telemetry topic.
# The broker's ACL allows every client exactly that.

set -euo pipefail

HOST=mqtt.reborn-project.eu
PORT=8883
CERT_DIR=""
CA_NAME=ca.pem
CERT_NAME=client.pem
KEY_NAME=client.key
TOPIC=""
INSECURE=0
TIMEOUT=10

usage() {
    sed -n '2,20p' "$0" | sed 's/^# \?//'
    cat <<EOF

Options:
  --host HOST      broker hostname (default: $HOST)
                   MUST match the broker certificate's CN/SAN, or TLS
                   verification fails before authentication is even attempted
  --port PORT      default: $PORT
  --certs DIR      directory holding the client certificate files (required)
  --ca NAME        default: $CA_NAME
  --cert NAME      default: $CERT_NAME
  --key NAME       default: $KEY_NAME
  --topic TOPIC    default: test/<CN of the client certificate>/mqtt-test
  --insecure       skip broker hostname verification (debugging only)
  -h, --help
EOF
}

die() { echo "mqtt-test: $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        --host)   HOST=$2; shift 2 ;;
        --port)   PORT=$2; shift 2 ;;
        --certs)  CERT_DIR=$2; shift 2 ;;
        --ca)     CA_NAME=$2; shift 2 ;;
        --cert)   CERT_NAME=$2; shift 2 ;;
        --key)    KEY_NAME=$2; shift 2 ;;
        --topic)  TOPIC=$2; shift 2 ;;
        --insecure) INSECURE=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option '$1' (try --help)" ;;
    esac
done

[ -n "$CERT_DIR" ] || die "--certs DIR is required (try --help)"
CERT_DIR=$(cd "$CERT_DIR" 2>/dev/null && pwd) || die "--certs directory not found"
for f in "$CA_NAME" "$CERT_NAME" "$KEY_NAME"; do
    [ -r "$CERT_DIR/$f" ] || die "missing or unreadable: $CERT_DIR/$f"
done

if [ -z "$TOPIC" ]; then
    CN=$(openssl x509 -in "$CERT_DIR/$CERT_NAME" -noout -subject -nameopt multiline \
         | sed -n 's/^ *commonName *= *//p')
    [ -n "$CN" ] || die "cannot read the CN of $CERT_DIR/$CERT_NAME"
    TOPIC="test/$CN/mqtt-test"
fi

# Native tools if present, otherwise the broker's own image. In the Docker case
# the certificate directory is mounted at /certs, so paths differ between the
# two - hence the $P prefix rather than absolute paths everywhere.
if command -v mosquitto_pub >/dev/null 2>&1 && command -v mosquitto_sub >/dev/null 2>&1; then
    P="$CERT_DIR"
    pub() { mosquitto_pub "$@"; }
    sub() { mosquitto_sub "$@"; }
    MODE="native mosquitto-clients"
else
    command -v docker >/dev/null 2>&1 \
        || die "need mosquitto-clients or docker (apt install mosquitto-clients)"
    P="/certs"
    # --network host so a broker on localhost is reachable; harmless for a
    # remote host. Linux only, which covers the server and WSL.
    pub() { docker run --rm --network host -v "$CERT_DIR:/certs:ro" \
                eclipse-mosquitto:2 mosquitto_pub "$@"; }
    sub() { docker run --rm --network host -v "$CERT_DIR:/certs:ro" \
                eclipse-mosquitto:2 mosquitto_sub "$@"; }
    MODE="eclipse-mosquitto image"
fi

TLS_ARGS=(--cafile "$P/$CA_NAME" --cert "$P/$CERT_NAME" --key "$P/$KEY_NAME")
[ "$INSECURE" = 1 ] && TLS_ARGS+=(--insecure)

PAYLOAD="mqtt-test $(date -Is) nonce=$RANDOM$RANDOM"
OUT=$(mktemp); trap 'rm -f "$OUT"' EXIT

echo "broker:  $HOST:$PORT"
echo "certs:   $CERT_DIR  ($MODE)"
echo "topic:   $TOPIC"
[ "$INSECURE" = 1 ] && echo "WARNING: --insecure, broker hostname is not verified"
echo

# --- 1. round trip ------------------------------------------------------------
echo "1. round trip with client certificate"
sub -h "$HOST" -p "$PORT" "${TLS_ARGS[@]}" -t "$TOPIC" -C 1 -W "$TIMEOUT" >"$OUT" 2>&1 &
subpid=$!
# Give the subscriber time to finish its TLS handshake before publishing;
# otherwise the message can be sent before anyone is listening.
sleep 2

if ! pub -h "$HOST" -p "$PORT" "${TLS_ARGS[@]}" -t "$TOPIC" -m "$PAYLOAD" 2>"$OUT.pub"; then
    kill "$subpid" 2>/dev/null || true
    echo "   FAIL: publish rejected"
    sed 's/^/   /' "$OUT.pub"; rm -f "$OUT.pub"
    die "the broker did not accept the client certificate"
fi
rm -f "$OUT.pub"

if wait "$subpid" && grep -qF "$PAYLOAD" "$OUT"; then
    echo "   PASS: published and received back"
else
    echo "   FAIL: message did not come back within ${TIMEOUT}s"
    sed 's/^/   /' "$OUT"
    die "publish succeeded but the round trip did not complete"
fi

# --- 2. negative: no certificate ----------------------------------------------
echo
echo "2. same publish WITHOUT a client certificate (must be refused)"
if pub -h "$HOST" -p "$PORT" --cafile "$P/$CA_NAME" \
       $([ "$INSECURE" = 1 ] && echo --insecure) \
       -t "$TOPIC" -m "should-be-refused" >/dev/null 2>&1; then
    echo "   FAIL: broker accepted a client with no certificate"
    die "require_certificate is not in effect - the broker is open"
fi
echo "   PASS: refused"

echo
echo "both checks passed"
