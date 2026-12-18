package main

import (
	"net/http"
	"regexp"
	"sort"
	"time"
)

// Words a radio edit bleeps. "damn" and "hell" are left out on purpose: they
// would flag a large part of the library and radio usually keeps them. Keep
// this list in step with CleanMode.swearPattern in the iOS app.
var swearWordRe = regexp.MustCompile(`(?i)\b(?:` + swearAlternation + `)\b`)

const swearAlternation = `(?:mother)?f+u+c+k\w*|f+u+k+(?:in|ing|er|ers)?|bull?shit\w*|shit\w*|bitch\w*|` +
	`nigg(?:a|as|az|er|ers)|puss(?:y|ies)|dick(?:s|head|heads)?|cocks?|cunts?|` +
	`ass(?:hole|holes|es)?|(?:dumb|jack|bad|smart)ass(?:es)?|whores?|hoes?|sluts?|` +
	`god ?damn\w*|faggots?|tits|titties`

// lyricsHaveSwears reports whether lyrics contain a bleepable word, or are a
// censored upload (swears replaced by "-"), which marks the song explicit too.
func lyricsHaveSwears(lyrics string) bool {
	return swearWordRe.MatchString(stripLRCTimestamps(lyrics)) || lyricsLookCensored(lyrics)
}

// explicitPaths lists the library-relative paths, without extension, of songs
// whose sidecar lyrics have swears. Clients match them against Song.path.
func explicitPaths(docs []lyricsDocument, raw map[string]string) []string {
	out := []string{}
	for _, d := range docs {
		if d.Path == "" {
			continue
		}
		if text, ok := raw[d.Path]; ok && lyricsHaveSwears(text) {
			out = append(out, d.Path)
		}
	}
	sort.Strings(out)
	return out
}

func (idx *lyricsIndex) explicitSnapshot() ([]string, time.Time) {
	idx.mu.RLock()
	defer idx.mu.RUnlock()
	return idx.explicit, idx.builtAt
}

// GET /lyrics/explicit → {"paths": [...], "builtAt": "..."}
// Paths are relative to the music folder and drop the file extension.
func (s *server) handleLyricsExplicit(w http.ResponseWriter, r *http.Request) {
	if s.lyrics == nil {
		writeJSON(w, http.StatusOK, map[string]any{"paths": []string{}})
		return
	}
	paths, built := s.lyrics.explicitSnapshot()
	if paths == nil {
		paths = []string{}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"paths":   paths,
		"count":   len(paths),
		"builtAt": built.UTC().Format(time.RFC3339),
	})
}
