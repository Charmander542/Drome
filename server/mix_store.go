package main

// Legacy tables from companion Daily/vibe mixes. Kept so existing DBs migrate
// cleanly; nothing writes to them after mixes moved on-device.
func (s *wishlistStore) migrateMixes() error {
	_, err := s.db.Exec(`
CREATE TABLE IF NOT EXISTS daily_mixes (
	owner      TEXT NOT NULL,
	day        TEXT NOT NULL,
	payload    TEXT NOT NULL,
	created_at TEXT NOT NULL,
	PRIMARY KEY (owner, day)
);
CREATE TABLE IF NOT EXISTS vibe_mixes (
	owner      TEXT NOT NULL,
	vibe       TEXT NOT NULL,
	day        TEXT NOT NULL,
	payload    TEXT NOT NULL,
	created_at TEXT NOT NULL,
	PRIMARY KEY (owner, vibe, day)
);
`)
	return err
}
