# Privacy

Aura runs locally and has no Aura account or backend. It reads current playback metadata from enabled local providers, sends enabled presence data directly to Discord Desktop, and sends enabled scrobbles directly to Last.fm. Apple Music and Spotify use AppleScript, YouTube Music uses the local YTMDesktop Companion Server, and TIDAL uses the macOS Now Playing metadata surface.

User-provided Last.fm API credentials and session tokens are stored in an owner-only file under `~/Library/Application Support/Aura`. Any custom Discord Application ID override and other preferences are stored in `UserDefaults`. Recent activity, queued scrobbles, and redacted diagnostics are stored locally with SwiftData. Aura does not intentionally collect telemetry or analytics.

Listening totals, charts, top artists, searches, and exports are calculated locally from those activity records. Users can choose a retention period, clear history at any time, and explicitly select a destination when exporting CSV data.

User-initiated Aura backups contain listening history, non-submitted queue records, and non-secret preferences. They exclude credentials, authorization tokens, artwork, diagnostics, health history, and machine-specific paths. Before restore, Aura keeps up to two automatic local rollback backups under Application Support. Backups you save as a file are not encrypted and go wherever you save them, so one saved in a synced folder leaves this Mac. The separate iCloud Drive backup is encrypted and needs a specially signed build.

Album artwork is read from the current player and kept in a bounded temporary cache for display. Listening history keeps a small thumbnail of each cover. When Discord sharing shows cover art, or when the player supplies no cover of its own, Aura sends the current track title, artist, and album to Apple's public catalog search. Discord receives the matched Apple-hosted artwork URL. Aura never makes this search in Private Mode. Aura never uploads local artwork bytes or sends them to its own service. Notification content contains only recovery guidance and, for a stuck scrobble, the affected track title.

So that quitting or restarting does not lose or double-count the current song, Aura keeps its listening progress in an owner-only file, `playback-session.json`, beside its database. Clearing history clears finished songs from it too. "Older plays" in Data settings searches Aura's own earlier database copies on this Mac and adds plays only when you confirm.

If automatic update checks are on, Aura asks GitHub for its latest release. That request contains no listening data.

Private Mode clears Discord presence and suppresses Last.fm updates. Removing the app does not automatically remove its local application data.
