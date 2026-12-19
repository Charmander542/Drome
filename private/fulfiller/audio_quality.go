package main

import (
	"os"
	"path/filepath"
	"strings"
)

// Tiny YouTube/WebM leftovers often land as *.opus with an EBML header and
// absurdly low bitrate (~10–20 kb/s). Treat those as non-library so wishlist
// downloads keep going and retag can replace them with real audio.
var (
	ebmlMagic = []byte{0x1A, 0x45, 0xDF, 0xA3}
	oggMagic  = []byte("OggS")
)

const (
	minAudioBytes int64 = 200_000 // ~200 KiB — empty/truncated junk
)

// audioFileLooksValid reports whether path is usable library audio (not an
// empty stub or a WebM/YouTube leftover mislabeled as .opus/.ogg).
// Any EBML header under those extensions is junk — YouTube often writes
// multi‑MB WebM files as *.opus (Mama's Boy was 2.5MB and poisoned "already have").
func audioFileLooksValid(path string) bool {
	info, err := os.Stat(path)
	if err != nil || info.IsDir() {
		return false
	}
	size := info.Size()
	if size < minAudioBytes {
		return false
	}
	ext := strings.ToLower(filepath.Ext(path))
	switch ext {
	case ".webm":
		return false
	case ".opus", ".ogg":
		// Reject YouTube WebM mislabeled as .opus, and anything that is not a
		// real Ogg bitstream (legitimate Opus/Vorbis starts with "OggS").
		if fileHasPrefix(path, ebmlMagic) || !fileHasPrefix(path, oggMagic) {
			return false
		}
	}
	return true
}

func fileHasPrefix(path string, magic []byte) bool {
	f, err := os.Open(path)
	if err != nil {
		return false
	}
	defer f.Close()
	buf := make([]byte, len(magic))
	n, err := f.Read(buf)
	if err != nil || n < len(magic) {
		return false
	}
	for i := range magic {
		if buf[i] != magic[i] {
			return false
		}
	}
	return true
}
