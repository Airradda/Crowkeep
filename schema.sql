-- Reference schema created by collector.nu through Nushell's query db command.

CREATE TABLE history_observation (
    id                  INTEGER PRIMARY KEY AUTOINCREMENT,
    source              TEXT NOT NULL,
    source_history_id   INTEGER NOT NULL,
    observed_at         INTEGER NOT NULL,
    url                 TEXT NOT NULL,
    grayjay_datetime    NOT NULL,
    position            NOT NULL,
    name                TEXT,
    serialized          BLOB,
    author_name         TEXT
);

-- typeof() retains storage-class changes. The marker expressions make NULL
-- deduplicate while keeping it distinct from empty text and empty blobs.
CREATE UNIQUE INDEX history_observation_payload_identity
ON history_observation (
    source,
    source_history_id,
    url,
    typeof(grayjay_datetime),
    grayjay_datetime,
    typeof(position),
    position,
    (name IS NULL),
    COALESCE(name, ''),
    typeof(serialized),
    COALESCE(serialized, X'')
);

CREATE TRIGGER history_observation_no_update
BEFORE UPDATE ON history_observation
BEGIN
    SELECT RAISE(ABORT, 'history_observation is append-only');
END;

CREATE TRIGGER history_observation_no_delete
BEFORE DELETE ON history_observation
BEGIN
    SELECT RAISE(ABORT, 'history_observation is append-only');
END;

CREATE VIEW history_observation_summary AS
SELECT
    id,
    source,
    source_history_id,
    observed_at,
    url,
    grayjay_datetime,
    position,
    name,
    author_name
FROM history_observation;
