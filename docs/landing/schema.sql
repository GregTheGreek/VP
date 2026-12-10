CREATE TABLE IF NOT EXISTS feedback (
  id INTEGER PRIMARY KEY,
  sender TEXT NOT NULL,
  at TEXT NOT NULL,
  kind TEXT NOT NULL,
  agent TEXT NOT NULL,
  os TEXT NOT NULL,
  arch TEXT NOT NULL,
  vp_version TEXT NOT NULL,
  error TEXT NOT NULL,
  tried TEXT NOT NULL,
  would_help TEXT NOT NULL,
  note TEXT NOT NULL,
  fingerprint TEXT NOT NULL,
  removed INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS feedback_by_sender ON feedback(sender, at);
CREATE INDEX IF NOT EXISTS feedback_by_time ON feedback(at);
CREATE INDEX IF NOT EXISTS feedback_by_fingerprint ON feedback(fingerprint);
CREATE TABLE IF NOT EXISTS feedback_groups (
  fingerprint TEXT PRIMARY KEY,
  status TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
