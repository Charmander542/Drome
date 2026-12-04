package main

import (
	"path/filepath"
	"testing"
	"time"
)

func TestListConnectDevicesNoDeadlock(t *testing.T) {
	dir := t.TempDir()
	store, err := openStore(filepath.Join(dir, "test.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()

	d := connectDevice{
		ID: "phone", Owner: "alice", Name: "iPhone", Platform: "ios",
		LastSeenAt: nowUnix(), Capabilities: []string{"audio"},
	}
	if err := store.upsertConnectDevice(d); err != nil {
		t.Fatal(err)
	}
	if err := store.putConnectSession(connectSession{
		Owner: "alice", ActiveDeviceID: "phone", UpdatedAt: nowUnix(),
		Snapshot: []byte("null"),
	}); err != nil {
		t.Fatal(err)
	}

	done := make(chan error, 1)
	go func() {
		_, err := store.listConnectDevices("alice")
		done <- err
	}()

	select {
	case err := <-done:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("listConnectDevices deadlocked (nested query with MaxOpenConns(1))")
	}
}

func TestListConnectCommandsSkipsExpired(t *testing.T) {
	store, err := openStore(filepath.Join(t.TempDir(), "test.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()

	old := float64(time.Now().Add(-connectCommandTTL-time.Hour).UnixMilli()) / 1000.0
	fresh := float64(time.Now().UnixMilli()) / 1000.0
	for _, c := range []connectCommand{
		{ID: "stale", Owner: "alice", Type: "play", FromDeviceID: "mac", TargetDeviceID: "phone", CreatedAt: old},
		{ID: "fresh", Owner: "alice", Type: "pause", FromDeviceID: "mac", TargetDeviceID: "phone", CreatedAt: fresh},
	} {
		// Insert directly: enqueue would sweep the stale row itself, but the
		// bug is a stale row still present when the app comes back.
		if _, err := store.db.Exec(`
INSERT INTO connect_commands(id, owner, type, from_device_id, target_device_id, seek_to, created_at, consumed)
VALUES(?,?,?,?,?,?,?,0)`, c.ID, c.Owner, c.Type, c.FromDeviceID, c.TargetDeviceID, c.SeekTo, c.CreatedAt); err != nil {
			t.Fatal(err)
		}
	}

	// A freshly launched app asks with after=0.
	cmds, err := store.listConnectCommands("alice", "phone", 0)
	if err != nil {
		t.Fatal(err)
	}
	if len(cmds) != 1 || cmds[0].ID != "fresh" {
		t.Fatalf("want only the fresh command, got %+v", cmds)
	}
}
