# Persistence and Migration Policy

Aura stores listening activity, queued scrobbles, bounded redacted diagnostics, and bounded integration-health events in SwiftData. The original public layout is represented by `AuraSchemaV0`; `AuraSchemaV1` adds optional insight fields and health events. `AuraMigrationPlan` is the only supported route for schema changes.

The explicit store lives at `~/Library/Application Support/Aura/Aura.store`. On first upgraded launch, Aura copies the historical `~/Library/Application Support/default.store` and its SQLite sidecars into that location while leaving the legacy files untouched. Before opening a store whose schema marker differs, Aura creates a physical backup and retains the newest two.

New stored fields must be optional or have a migration stage and fixtures covering every public schema. A migration must never overwrite the only copy of a store. If the persistent container cannot open, Aura starts with an in-memory recovery session and offers retry, latest-physical-backup restore, or a fresh store. A failed store is moved into `FailedStores` rather than deleted.

Listening history has no record limit: Aura removes plays only when the person chooses a retention period or clears history. (Earlier versions deleted the oldest play once 5,000 were stored.) Stored covers are 160-pixel JPEG thumbnails, kept for the most recent plays; larger covers written by earlier versions are shrunk once, after launch. "Older plays" in Data settings reads temporary copies of `StoreBackups`, `FailedStores` and the legacy PresenceFM store, and adds only plays that are missing.

The session checkpoint (`playback-session.json`, owner-only) holds the current song's progress so a restart neither loses nor repeats it.

The other bounds are 1,000 diagnostic records, and 200 health events. Submitted scrobbles remain visible through one queue-drain cycle and are then removed. Pending and permanently failed queues warn before their respective 5,000 and 500 record hard limits; new work is rejected with an explicit notification rather than silently discarded.

Migration tests cover the V0→V1 SwiftData stage, older optional fields, legacy-file copying, two-backup retention, restore, and fresh-store preservation. Release QA must still include an upgrade using preserved real data from the previous public version.
