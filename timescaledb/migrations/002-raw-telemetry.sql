-- Raw telemetry, stored exactly as received: the payload format is not defined
-- yet, so nothing is parsed away. Typed tables or views come once it is.
SET LOCAL ROLE admin;

CREATE TABLE raw.messages (
    received_at  timestamptz NOT NULL DEFAULT now(),
    device       text        NOT NULL,   -- certificate CN, from the MQTT topic
    topic        text        NOT NULL,
    payload      bytea       NOT NULL,
    payload_json jsonb                   -- set when the payload parses as JSON
);
SELECT create_hypertable('raw.messages', by_range('received_at'));
CREATE INDEX ON raw.messages (device, received_at DESC);

-- Filled by the ingester the first time it sees a device.
CREATE TABLE meta.devices (
    device     text        PRIMARY KEY,
    first_seen timestamptz NOT NULL DEFAULT now()
);
