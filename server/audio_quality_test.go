package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestAudioFileLooksValidRejectsTinyAndWebMOpus(t *testing.T) {
	dir := t.TempDir()

	tiny := filepath.Join(dir, "tiny.flac")
	if err := os.WriteFile(tiny, make([]byte, 1000), 0o644); err != nil {
		t.Fatal(err)
	}
	if audioFileLooksValid(tiny) {
		t.Fatal("tiny flac should be invalid")
	}

	webmOpus := filepath.Join(dir, "stub.opus")
	payload := append(append([]byte{}, ebmlMagic...), make([]byte, 400_000)...)
	if err := os.WriteFile(webmOpus, payload, 0o644); err != nil {
		t.Fatal(err)
	}
	if audioFileLooksValid(webmOpus) {
		t.Fatal("webm opus stub should be invalid")
	}

	// Multi-MB YouTube WebM still must be rejected (size gate alone is not enough).
	bigWebm := filepath.Join(dir, "big.opus")
	bigPayload := append(append([]byte{}, ebmlMagic...), make([]byte, 2_500_000)...)
	if err := os.WriteFile(bigWebm, bigPayload, 0o644); err != nil {
		t.Fatal(err)
	}
	if audioFileLooksValid(bigWebm) {
		t.Fatal("large webm-as-opus must be invalid")
	}

	okFLAC := filepath.Join(dir, "ok.flac")
	if err := os.WriteFile(okFLAC, make([]byte, 2_000_000), 0o644); err != nil {
		t.Fatal(err)
	}
	if !audioFileLooksValid(okFLAC) {
		t.Fatal("normal-sized flac should be valid")
	}

	okOpus := filepath.Join(dir, "ok.opus")
	if err := os.WriteFile(okOpus, append([]byte("OggS"), make([]byte, 500_000)...), 0o644); err != nil {
		t.Fatal(err)
	}
	if !audioFileLooksValid(okOpus) {
		t.Fatal("OggS opus should be valid")
	}

	riffOpus := filepath.Join(dir, "riff.opus")
	if err := os.WriteFile(riffOpus, append([]byte("RIFF"), make([]byte, 500_000)...), 0o644); err != nil {
		t.Fatal(err)
	}
	if audioFileLooksValid(riffOpus) {
		t.Fatal("non-Ogg opus must be invalid")
	}
}
