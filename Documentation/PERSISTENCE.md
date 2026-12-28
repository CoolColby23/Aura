# Persistence and Migration Policy

Aura stores listening activity, queued scrobbles, bounded redacted diagnostics, and bounded integration-health events in SwiftData. The original public layout is represented by `AuraSchemaV0`; `AuraSchemaV1` adds optional insight fields and health events; `AuraSchemaV2` adds the Last.fm account and the history record of each waiting play. A store opened by a newer schema cannot be opened by an older release. `AuraMigrationPlan` is the only supported route for schema changes.

The explicit store lives at `~/Library/Application Support/Aura/Aura.store`. On first upgraded launch, Aura copies the historical `~/Library/Application Support/default.store` and its SQLite sidecars into that location while leaving the legacy files untouched. Before opening a store whose schema marker differs, Aura creates a physical backup and retains the newest two. It makes one per upgrade, so a store that keeps failing to open cannot push out a good backup.

New stored fields must be optional or have a migration stage and fixtures covering every public schema. A migration must never overwrite the only copy of a store. If the persistent container cannot open, Aura keeps new plays in a stand-in store (`RecoverySession/`, owner-only), merges them into the real store the next time it opens, and offers retry, latest-physical-backup restore, or a fresh store. A failed store is moved into `FailedStores` rather than deleted.

A restore copies the backup beside the store and checks it with SQLite before touching the current files. The swap is recorded in `.store-replacement.json` first, so an interrupted one is finished or undone on the next launch.

Nothing is sent to Last.fm before its queue entry is on disk. A play and its queue entry are saved together. Waiting plays are sent only while their own account is signed in; those with no recorded account wait until the person assigns them in Pending Plays.

Listening history has no record limit: Aura removes plays only when the person chooses a retention period or clears history. (Earlier versions deleted the oldest play once 5,000 were stored.) Stored covers are 160-pixel JPEG thumbnails, kept for the most recent plays; larger covers written by earlier versions are shrunk once, after launch. "Older plays" in Data settings reads temporary copies of `StoreBackups`, `FailedStores` and the legacy PresenceFM store, and adds only plays that are missing.

The session checkpoint (`playback-session.json`, owner-only) holds the current song's progress so a restart neither loses nor repeats it.

The other bounds are 1,000 diagnostic records, and 200 health events. Submitted scrobbles remain visible through one queue-drain cycle and are then removed. Pending and permanently failed queues warn before their respective 5,000 and 500 record hard limits; new work is rejected with an explicit notification rather than silently discarded.

Migration tests cover the V0→V1 and V1→V2 SwiftData stages, older optional fields, legacy-file copying, two-backup retention, restore, and fresh-store preservation. To check a store written by a released build, set `AURA_RELEASED_STORE` to a copy of it and run `swift test --filter ReleasedDatabaseTests`. Release QA must still include an upgrade using preserved real data from the previous public version.
