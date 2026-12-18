package main

import (
	"testing"
)

func TestShareImportedPlaylist(t *testing.T) {
	cases := []struct {
		owner string
		want  bool
	}{
		{"cvanhook", false},
		{"CVanHook", false},
		{" CVANHOOK ", false},
		{"alice", true},
		{"bubba", true},
		{"", true},
	}
	for _, tc := range cases {
		if got := shareImportedPlaylist(tc.owner); got != tc.want {
			t.Fatalf("shareImportedPlaylist(%q)=%v want %v", tc.owner, got, tc.want)
		}
	}
}
