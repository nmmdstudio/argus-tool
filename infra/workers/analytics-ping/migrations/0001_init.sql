-- Analytics ping worker schema — shared/specs/analytics-ping-v1.md §5.
-- Stores ONE row per install_id with DAY granularity only (last_seen_date).
-- No IP addresses, no user agents, no timestamps, no headers — ever.
CREATE TABLE IF NOT EXISTS active_installs (
    install_id     TEXT PRIMARY KEY,
    platform       TEXT NOT NULL CHECK (platform IN ('macos', 'linux', 'windows', 'ios', 'android')),
    last_seen_date TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_active_installs_last_seen ON active_installs (last_seen_date);
