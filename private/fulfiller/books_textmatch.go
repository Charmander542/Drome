package main

// Text matching for book releases, ported from Shelfmark's core/text_match.py
// and core/author_match.py.

import (
	"regexp"
	"strconv"
	"strings"
	"unicode"

	"golang.org/x/text/unicode/norm"
)

var (
	foldReplacer = strings.NewReplacer("ß", "ss", "æ", "ae", "œ", "oe", "ø", "o", "ł", "l", "đ", "d", "ð", "d", "þ", "th", "ı", "i")
	nonAlnumRe   = regexp.MustCompile(`[^a-z0-9]+`)
	bookStopword = map[string]bool{"a": true, "an": true, "the": true, "of": true, "and": true, "or": true, "to": true, "in": true, "on": true, "for": true, "with": true, "is": true, "by": true}
	smallNumbers = map[string]string{
		"i": "1", "ii": "2", "iii": "3", "iv": "4", "v": "5", "vi": "6", "vii": "7", "viii": "8", "ix": "9", "x": "10",
		"xi": "11", "xii": "12", "xiii": "13", "xiv": "14", "xv": "15", "xvi": "16", "xvii": "17", "xviii": "18", "xix": "19", "xx": "20",
		"one": "1", "two": "2", "three": "3", "four": "4", "five": "5", "six": "6", "seven": "7", "eight": "8", "nine": "9", "ten": "10",
		"eleven": "11", "twelve": "12", "thirteen": "13", "fourteen": "14", "fifteen": "15", "sixteen": "16", "seventeen": "17",
		"eighteen": "18", "nineteen": "19", "twenty": "20",
	}
	bundleWordRe   = regexp.MustCompile(`(?i)\b(omnibus|collection|complete series|box ?set|boxset|bundle|anthology|trilogy|duology|series \d+-\d+)\b`)
	bundleRangeRe  = regexp.MustCompile(`(?i)\b(books?|vols?\.?|volumes?)\s*\d{1,3}\s*(-|–|to|thru|through)\s*\d{1,3}\b`)
	derivativeRe   = regexp.MustCompile(`(?i)\b(summary|analysis|workbook|sparknotes|abridged|dramati[sz]ed|adaptation|drama|radio play|soundtrack|study guide|graphic novel|cliffs ?notes)\b`)
	unabridgedRe   = regexp.MustCompile(`(?i)\bunabridged\b`)
	langTagRe      = regexp.MustCompile(`(?i)[(\[]\s*(?:in\s+)?([a-z]{3,12})\s+(edition|version|translation|audiobook|audio|narration|language)\s*[)\]]`)
	trailParenRe   = regexp.MustCompile(`\s*\([^)]*\)\s*$`)
	altTitleRe     = regexp.MustCompile(`(?i),\s+or\s+.*$`)
	titleColonRe   = regexp.MustCompile(`^(.+?)\s*:\s*(.+)$`)
	seriesPosRe    = regexp.MustCompile(`(?i)^(book|part|volume|vol\.?|episode)\s+(\d+|[ivxlcdm]+|one|two|three|four|five|six|seven|eight|nine|ten)\b`)
	genreDescRe    = regexp.MustCompile(`(?i)^(a novel|an?\s+.+\s+(novel|novella|story|memoir|tale|thriller|mystery|romance|adventure|epic|saga|chronicle|fantasy))$`)
	initialRe      = regexp.MustCompile(`^[A-Za-z]$|^([A-Za-z]\.)+[A-Za-z]?$`)
	authorNoise    = map[string]bool{"jr": true, "sr": true, "ii": true, "iii": true, "iv": true, "phd": true, "md": true, "dr": true, "mr": true, "mrs": true, "ms": true, "et": true, "al": true, "and": true, "the": true}
	bookTitleNoise = regexp.MustCompile(`(?i)\s*[\(\[](unabridged|abridged|audiobook|audio book|a novel|novel)[\)\]]`)
	// Language names we recognise in release titles → ISO 639-1.
	languageNames = map[string]string{
		"english": "en", "german": "de", "deutsch": "de", "french": "fr", "francais": "fr", "spanish": "es", "espanol": "es",
		"italian": "it", "italiano": "it", "dutch": "nl", "nederlands": "nl", "portuguese": "pt", "russian": "ru", "polish": "pl",
		"swedish": "sv", "norwegian": "no", "danish": "da", "finnish": "fi", "czech": "cs", "hungarian": "hu", "japanese": "ja",
		"chinese": "zh", "korean": "ko", "turkish": "tr", "greek": "el", "hebrew": "he", "arabic": "ar", "hindi": "hi",
	}
	langCodeTokens = map[string]string{"ger": "de", "deu": "de", "fre": "fr", "fra": "fr", "spa": "es", "ita": "it", "dut": "nl", "nld": "nl", "rus": "ru", "pol": "pl", "eng": "en"}
)

// foldText lowercases and strips accents (NFKD, drop combining marks).
func foldText(s string) string {
	s = strings.ToLower(s)
	var b strings.Builder
	for _, r := range norm.NFKD.String(s) {
		if unicode.Is(unicode.Mn, r) {
			continue
		}
		b.WriteRune(r)
	}
	return foldReplacer.Replace(b.String())
}

// bookTokens splits folded text into canonical tokens (roman numerals and
// number words become digits; leading zeros dropped).
func bookTokens(s string) []string {
	var out []string
	for _, t := range nonAlnumRe.Split(foldText(s), -1) {
		if t == "" {
			continue
		}
		if d, ok := smallNumbers[t]; ok {
			t = d
		} else if n, err := strconv.Atoi(t); err == nil && len(t) < 6 {
			t = strconv.Itoa(n)
		}
		out = append(out, t)
	}
	return out
}

func significantTokens(s string) []string {
	var out []string
	for _, t := range bookTokens(s) {
		if bookStopword[t] {
			continue
		}
		if len(t) == 1 && (t[0] < '0' || t[0] > '9') {
			continue
		}
		out = append(out, t)
	}
	return out
}

// titleMatchRatio is the share of the book's significant title tokens found
// in the release title (Shelfmark requires ≥ 0.85).
func titleMatchRatio(bookTitle, release string) float64 {
	want := significantTokens(bookTitle)
	if len(want) == 0 {
		return 0
	}
	have := map[string]bool{}
	for _, t := range bookTokens(release) {
		have[t] = true
	}
	hit := 0
	for _, t := range want {
		if have[t] {
			hit++
		}
	}
	return float64(hit) / float64(len(want))
}

// authorSurname: "Last, First" → Last; otherwise the last non-numeral token.
func authorSurname(author string) string {
	author = strings.TrimSpace(author)
	if i := strings.Index(author, ","); i > 0 {
		toks := bookTokens(author[:i])
		if len(toks) > 0 {
			return toks[len(toks)-1]
		}
	}
	toks := bookTokens(author)
	for i := len(toks) - 1; i >= 0; i-- {
		t := toks[i]
		if authorNoise[t] {
			continue
		}
		if _, err := strconv.Atoi(t); err == nil {
			continue
		}
		return t
	}
	return ""
}

// releaseMentionsAuthor: the surname appears in the release title or the
// indexer-provided author field.
func releaseMentionsAuthor(author, releaseTitle, releaseAuthor string) bool {
	sur := authorSurname(author)
	if sur == "" {
		return false
	}
	for _, t := range bookTokens(releaseTitle + " " + releaseAuthor) {
		if t == sur {
			return true
		}
	}
	return false
}

func looksLikeBundle(title string) bool {
	if strings.Contains(strings.ToLower(title), "complete and unabridged") {
		title = strings.ReplaceAll(strings.ToLower(title), "complete and unabridged", "")
	}
	return bundleWordRe.MatchString(title) || bundleRangeRe.MatchString(title)
}

// looksDerivative: a summary/study guide/dramatization rather than the book —
// unless the book's own title contains that word.
func looksDerivative(bookTitle, release string) bool {
	m := derivativeRe.FindString(release)
	if m == "" {
		return false
	}
	if strings.EqualFold(m, "abridged") && unabridgedRe.MatchString(release) {
		return false
	}
	return !strings.Contains(strings.ToLower(bookTitle), strings.ToLower(m))
}

// releaseLanguage guesses a release's language from tags like "[German
// Edition]", "(Deutsch)" or a GER/FRE token. "" = unknown.
func releaseLanguage(title string) string {
	if m := langTagRe.FindStringSubmatch(title); len(m) > 1 {
		if code, ok := languageNames[strings.ToLower(m[1])]; ok {
			return code
		}
	}
	for _, t := range bookTokens(title) {
		if code, ok := languageNames[t]; ok && code != "en" {
			return code
		}
		if code, ok := langCodeTokens[t]; ok {
			return code
		}
	}
	return ""
}

// simplifyAuthorForSearch: "Last, First" → "First Last", drop initials
// (indexers rarely spell them the same way).
func simplifyAuthorForSearch(author string) string {
	author = strings.TrimSpace(author)
	if i := strings.Index(author, ","); i > 0 {
		author = strings.TrimSpace(author[i+1:]) + " " + strings.TrimSpace(author[:i])
	}
	var kept []string
	for _, t := range strings.Fields(author) {
		if initialRe.MatchString(t) {
			continue
		}
		kept = append(kept, t)
	}
	if len(kept) == 0 {
		return author
	}
	return strings.Join(kept, " ")
}

// computeSearchTitle trims a title down to what indexers will match:
// drops "(…)" tails and ", or …" alternates, and "Series: Title" prefixes.
func computeSearchTitle(title, subtitle, series string) string {
	t := strings.TrimSpace(altTitleRe.ReplaceAllString(trailParenRe.ReplaceAllString(title, ""), ""))
	if m := titleColonRe.FindStringSubmatch(t); len(m) == 3 {
		prefix, suffix := strings.TrimSpace(m[1]), strings.TrimSpace(m[2])
		switch {
		case series != "" && strings.EqualFold(prefix, series):
			if !seriesPosRe.MatchString(suffix) && !genreDescRe.MatchString(suffix) {
				return suffix
			}
		case subtitle != "" && strings.Contains(strings.ToLower(suffix), strings.ToLower(subtitle)):
			return prefix
		case genreDescRe.MatchString(suffix):
			return prefix
		}
	}
	if t == "" {
		return title
	}
	return t
}

// stripBookTitleNoise drops "(Unabridged)" and similar from a title.
func stripBookTitleNoise(s string) string {
	return strings.TrimSpace(bookTitleNoise.ReplaceAllString(s, ""))
}
