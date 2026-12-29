# Listening History CSV v1

Aura exports visible, filtered listening history as UTF-8 CSV with RFC 4180-style quoting and a trailing newline. Timestamps use ISO 8601 and durations use decimal seconds.

The frozen column order is:

```text
schema_version,id,started_at,finalized_at,title,artist,album,platform,outcome,duration_seconds,listening_seconds,persistent_id
```

`schema_version` is `1`. Optional or unavailable values are empty, except an unavailable platform is written as `Unknown platform`. A title, artist, album, platform or persistent ID that starts with `=`, `+`, `-`, `@`, a tab or a line break has an apostrophe (`'`) added in front, so spreadsheet apps show it as text instead of running it as a formula. Aura does not import CSV files; use a Aura backup for lossless restore.
