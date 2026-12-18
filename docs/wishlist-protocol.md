# Wishlist protocol

Boop's companion server keeps a **wishlist**: songs, albums, playlists and books
a listener wants but doesn't have in their library yet. The app only ever says
"I want this" and asks "what's still wanted?". What happens next is up to the
server: the basic Boop server just keeps the list and notices when an item
shows up in the Navidrome library (because you bought it and added it, for
example). Other software can read the list through the integration API below.

All app routes use the same Subsonic-style auth as the rest of the companion
(`u`, `t`, `s` query parameters, checked against Navidrome).

## Songs, albums and playlists

### `POST /wishlist`

Body: `{"url": "<link or pasted text>"}` or `{"urls": ["<link>", …]}` (40 at most).
Links are Spotify track, album or playlist links; a pasted block of text is
searched for links.

- A track link answers `201` (or `200` if it was already wanted) with one
  **entry**. A song the library already has answers `200` with
  `"status": "inLibrary"` and isn't added.
- An album or playlist link adds each track that isn't already in the library
  and answers with an **import**:

```json
{
  "kind": "albumImport",            // or "playlistImport"
  "albumId": "…", "albumName": "…", // albumImport
  "playlistId": "…", "playlistName": "…", // playlistImport
  "added": 9, "skippedOwned": 3,
  "entries": [ <entry>, … ],
  "sourcePlaylistId": "…", "sourcePlaylistName": "…",
  "failed": ["<link>: reason", …]   // batches only
}
```

### `GET /wishlist`

`{"entries": [<entry>, …]}`, newest first. An **entry**:

```json
{
  "id": 12,
  "owner": "ann",
  "kind": "track",                  // track | album | playlist
  "spotifyId": "…", "spotifyUrl": "…",
  "title": "…", "artist": "…", "album": "…",
  "coverUrl": "…",
  "status": "wanted",
  "acquired": false,
  "createdAt": "2026-12-18T20:00:00Z",
  "sourcePlaylistId": "…", "sourcePlaylistName": "…",
  "sharedWith": ["bob"], "sharedBy": "…" // see sharing below
}
```

`status` is always `wanted`. When an item turns up in the library the server
takes it off the list and records an **arrival** (below), so the app never sees
any other state.

### `DELETE /wishlist/{id}`

Removes one entry. `DELETE /wishlist/source/{playlistId}` removes every entry
that came from one imported album or playlist.

### `PATCH /wishlist/{id}`

Body `{"acquired": true}`: the listener says they have it now ("Got it"). The
entry is removed.

### `GET /wishlist/arrivals?limit=50`

Wished songs that have since appeared in the library, newest first:
`{"arrivals": [{"id", "title", "artist", "album", "albumArtist", "coverUrl", "spotifyUrl", "arrivedAt"}]}`.
Home's "New in your library" uses it.

### Sharing

`POST /wishlist/{id}/share` and `POST /wishlist/share` with
`{"user": "name", "remove": false}` share one entry, or the whole list, with
another listener on the same server.

### Finding things to wish for

- `GET /spotify/search?q=…&type=track,album&limit=10`
- `GET /spotify/album/{id}/tracks`, so the app can wish for only the missing
  songs of an album
- `GET /spotify/artist-image?name=…`

## Books

### `GET /books/search?q=…&kind=audiobook|ebook`

Book metadata (title, authors, cover, series…) from public catalogues, with
`owned` listing the formats already in the audiobook folder.

### `POST /books/wishes`

Body: `{"book": <book from search>, "kind": "audiobook" | "ebook"}`. Answers
`201` with a **book wish**:

```json
{
  "id": 4, "kind": "audiobook",
  "book": <book>,
  "status": "wanted",               // wanted | inLibrary
  "createdAt": "…"
}
```

### `GET /books/wishes`

`{"wishes": [<book wish>, …]}`. A wish turns `inLibrary` once a matching book
is in the audiobook folder; it stays listed for a week so the listener sees it.

### `DELETE /books/wishes/{id}`

Removes a book wish.

## Integration API

For software that acts on the wishlist (a shopping reminder, a purchase
tracker, anything else). Off unless `DROME_INTEGRATION_TOKEN` is set; every
call sends `Authorization: Bearer <token>`.

- `GET /integrations/wishes`: every wanted entry across all listeners, with
  `owner`, `isrc`, `upc`, `spotifyAlbumId` and `albumArtist` added.
- `POST /integrations/wishes/{id}/check`: look for the item in the library
  now instead of waiting for the next periodic check. Answers
  `{"inLibrary": true|false}`.
- `POST /integrations/wishes/{id}/done`: the item is in the library. For
  wished playlists, which the check can't match song by song.
- `GET /integrations/books`: every wanted book wish, with `owner`.
- `POST /integrations/books/{id}/check`: same, for a book.
- `POST /integrations/scan`: ask Navidrome to rescan the library.

The server checks wanted items against the library every few minutes on its
own (`DROME_WISHLIST_CHECK_INTERVAL`, default `5m`), so an integration never
has to call `check`. It only makes arrivals show up sooner.
