"""MQTT ingester: stores device telemetry in raw.messages through PostgREST.

Subscribes to bms/+/telemetry/# and posts what arrives to PostgREST as the
GoTrue service account (role `ingest`). A message is acknowledged to the broker
only once PostgREST has stored it; until then the broker keeps it, so nothing
is lost while the API is down. Delivery is at least once: if the connection
drops between storing and acknowledging, the broker sends the message again
and it is stored twice. See docs/runbook-mosquitto.md.
"""

import json
import os
import queue
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone

import paho.mqtt.client as mqtt

MQTT_HOST = os.environ["MQTT_HOST"]
GOTRUE_URL = os.environ["GOTRUE_URL"]
POSTGREST_URL = os.environ["POSTGREST_URL"]
EMAIL = os.environ["INGEST_EMAIL"]
PASSWORD = os.environ["INGEST_PASSWORD"]
TOPIC = "bms/+/telemetry/#"
BATCH_MAX = 500

inbox = queue.Queue()
# Counts disconnects. A message is acknowledged only on the connection it
# arrived on; after a reconnect the broker sends unacknowledged ones again.
connection = 0


def post(url, body, headers=None):
    """POSTs JSON. Returns (status, response body)."""
    req = urllib.request.Request(
        url, data=json.dumps(body).encode(), method="POST",
        headers={"Content-Type": "application/json", **(headers or {})})
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()


class Api:
    """PostgREST as the service account. Logs in again halfway through the
    token's lifetime, or when PostgREST rejects the token."""

    def __init__(self):
        self.token = None
        self.renew_at = 0.0

    def login(self):
        status, body = post(f"{GOTRUE_URL}/token?grant_type=password",
                            {"email": EMAIL, "password": PASSWORD})
        if status != 200:
            raise RuntimeError(f"login refused ({status}): {body[:200]!r}")
        data = json.loads(body)
        self.token = data["access_token"]
        self.renew_at = time.monotonic() + data["expires_in"] / 2

    def insert(self, schema, table, rows, prefer):
        if self.token is None or time.monotonic() > self.renew_at:
            self.login()
        # return=minimal: `ingest` may insert but not read, so PostgREST must
        # not return the inserted rows.
        status, body = post(f"{POSTGREST_URL}/{table}", rows, {
            "Authorization": f"Bearer {self.token}",
            "Content-Profile": schema,
            "Prefer": prefer,
        })
        if status == 401:
            self.token = None
        if status not in (200, 201):
            raise RuntimeError(f"{schema}.{table}: {status} {body[:300]!r}")


def reject(constant):
    raise ValueError(constant)


def as_json(payload):
    """The payload as JSON, or None. Also None for what jsonb can't store
    (NaN, Infinity, the NUL character), so one odd message can't block all
    others."""
    try:
        value = json.loads(payload, parse_constant=reject)
    except (ValueError, RecursionError):
        return None
    return None if "\\u0000" in json.dumps(value) else value


def row(received_at, msg):
    return {
        "received_at": received_at,
        # bms/<device>/telemetry/...: the broker's ACL lets a device publish
        # only under its own certificate CN, so this names the sender.
        "device": msg.topic.split("/")[1],
        "topic": msg.topic,
        "payload": "\\x" + msg.payload.hex(),  # bytea, stored as received
        "payload_json": as_json(msg.payload),
    }


def on_connect(client, userdata, flags, reason_code, properties):
    if reason_code.is_failure:
        print(f"connection refused: {reason_code}")
        return
    print(f"connected to {MQTT_HOST} (session present: {flags.session_present})")
    client.subscribe(TOPIC, qos=1)


def on_disconnect(client, userdata, flags, reason_code, properties):
    global connection
    connection += 1
    print(f"disconnected: {reason_code}")


def on_message(client, userdata, msg):
    inbox.put((connection, datetime.now(timezone.utc).isoformat(), msg))


def take_batch():
    """Waits for one message, then takes whatever else is already waiting.
    The broker sends only a few unacknowledged messages at a time, so waiting
    for more would only add delay."""
    batch = [inbox.get()]
    while len(batch) < BATCH_MAX:
        try:
            batch.append(inbox.get_nowait())
        except queue.Empty:
            break
    return batch


def store(api, batch, known_devices):
    """Stores the batch, retrying until PostgREST accepts it, and returns what
    it stored. Messages from an earlier connection are left out: the broker
    sends them again."""
    delay = 1
    while True:
        batch = [m for m in batch if m[0] == connection]
        if not batch:
            return batch
        rows = [row(received_at, msg) for _, received_at, msg in batch]
        try:
            new = {}
            for r in rows:
                if r["device"] not in known_devices:
                    new.setdefault(r["device"], r["received_at"])
            if new:
                api.insert("meta", "devices",
                           [{"device": d, "first_seen": t} for d, t in new.items()],
                           "resolution=ignore-duplicates,return=minimal")
                known_devices.update(new)
            api.insert("raw", "messages", rows, "return=minimal")
            return batch
        except Exception as e:  # never drop data: retry whatever went wrong
            print(f"storing {len(rows)} messages failed, retrying in {delay}s: {e}")
            time.sleep(delay)
            delay = min(delay * 2, 60)


def main():
    client = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id="ingester",
                         clean_session=False, manual_ack=True)
    client.tls_set(ca_certs="/certs/ca.pem", certfile="/certs/client.pem",
                   keyfile="/certs/client.key")
    client.on_connect = on_connect
    client.on_disconnect = on_disconnect
    client.on_message = on_message
    client.reconnect_delay_set(min_delay=1, max_delay=60)
    client.connect_async(MQTT_HOST, 8883, keepalive=60)
    client.loop_start()

    api, known_devices = Api(), set()
    stored, since = 0, time.monotonic()
    while True:
        batch = store(api, take_batch(), known_devices)
        for conn, _, msg in batch:
            if conn == connection and msg.qos > 0:
                client.ack(msg.mid, msg.qos)
        stored += len(batch)
        if time.monotonic() - since >= 60:
            print(f"stored {stored} messages in the last {time.monotonic() - since:.0f}s")
            stored, since = 0, time.monotonic()


if __name__ == "__main__":
    main()
