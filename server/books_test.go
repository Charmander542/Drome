package main

import (
	"testing"
)

func TestTitleMatchAndAuthor(t *testing.T) {
	if r := titleMatchRatio("Project Hail Mary", "Andy Weir - Project Hail Mary (Unabridged) [M4B]"); r < 0.85 {
		t.Fatalf("ratio %v", r)
	}
	if r := titleMatchRatio("The Way of Kings", "Words of Radiance"); r >= 0.85 {
		t.Fatalf("different book matched: %v", r)
	}
	if r := titleMatchRatio("Book Two", "Book II"); r < 0.85 {
		t.Fatalf("roman numeral canonicalisation: %v", r)
	}
	if !releaseMentionsAuthor("Weir, Andy", "Project Hail Mary - Andy Weir", "") {
		t.Fatal("surname from 'Last, First'")
	}
	if !looksLikeBundle("Stormlight Archive Books 1-4") || looksLikeBundle("Dune (Complete and Unabridged)") {
		t.Fatal("bundle detection")
	}
	if !looksDerivative("Atomic Habits", "Summary of Atomic Habits") || looksDerivative("Atomic Habits", "Atomic Habits (Unabridged)") {
		t.Fatal("derivative detection")
	}
}

func TestComputeSearchTitle(t *testing.T) {
	cases := map[[3]string]string{
		{"Mistborn: The Final Empire", "", "Mistborn"}:  "The Final Empire",
		{"Mistborn: Book One", "", "Mistborn"}:          "Mistborn: Book One",
		{"Circe: A Novel", "", ""}:                      "Circe",
		{"The Hobbit, or There and Back Again", "", ""}: "The Hobbit",
		{"Sapiens (Illustrated Edition)", "", ""}:       "Sapiens",
	}
	for in, want := range cases {
		if got := computeSearchTitle(in[0], in[1], in[2]); got != want {
			t.Errorf("%v → %q, want %q", in, got, want)
		}
	}
	if got := simplifyAuthorForSearch("Tolkien, J. R. R."); got != "Tolkien" {
		t.Errorf("simplify: %q", got)
	}
}

func TestMergeBookMetas(t *testing.T) {
	hc := []bookMeta{{ID: "hardcover:1", Title: "Project Hail Mary", Authors: []string{"Andy Weir"}, Series: ""}}
	ol := []bookMeta{
		{ID: "openlibrary:OL1W", Title: "Project Hail Mary", Authors: []string{"Andy Weir"}, ISBN: "9780593135204", CoverURL: "c"},
		{ID: "openlibrary:OL2W", Title: "The Martian", Authors: []string{"Andy Weir"}},
	}
	got := mergeBookMetas([][]bookMeta{hc, ol})
	if len(got) != 2 || got[0].ID != "hardcover:1" || got[0].ISBN != "9780593135204" || got[0].CoverURL != "c" {
		t.Fatalf("merged %+v", got)
	}
}
