# Changelog

## Unreleased

### Keeping your history safe

- Restoring a database backup checks the backup first, and a restore that is interrupted no longer leaves a mix of old and new files.
- If Aura can't open its database, new plays are kept in a separate file and added once the database opens again. They used to be lost when Aura quit.
- A play that couldn't be saved is no longer shown as waiting for Last.fm.
- Clearing history can no longer bring back a play that had just ended.
- Automatic backups no longer delete other backup files you put in the same folder.
- Restarting from recovery waits for Aura to quit completely before opening it again.

### Last.fm

- Waiting plays remember which Last.fm account they are for and are only sent to that account. Plays that were already waiting before this update stay on hold until you confirm them in Pending Plays.
- Turning on Private Mode, turning off Last.fm or signing out stops plays and Now Playing updates that are about to be sent.
- Canceling a sign-in or disconnecting can no longer be undone by a late answer from Last.fm, and the previous account's plays no longer appear afterward.
- When Last.fm asks Aura to slow down, all plays wait instead of each one counting as failed.
- Older plays marked as waiting that are no longer in the queue show as Played, because Aura can't tell whether they reached Last.fm.
- Restoring a backup waits for a play that is being sent.
- Players that report an impossible track length no longer crash Aura.

### Discord, artwork and players

- Discord shows as connected only after it accepts an update, and Aura shows the reason when Discord refuses one.
- Private Mode no longer downloads covers from the internet.
- Very large cover images are refused before they are loaded.
- A music app that is slow to answer no longer delays the one that is playing, and short songs are no longer missed when Aura is busy.

### Other fixes

- Notifications that macOS didn't accept are tried again.
- Notifications and Shortcuts open the Aura window even when it is closed.
- The widget stops showing a paused song after an hour.
- Exported history can't run as formulas in a spreadsheet.
- Encrypted iCloud Backup is no longer offered in versions of Aura that can't use iCloud Drive.

## 2.0.2 - 2026-12-26

### Counting plays

- A song that was already paused past its halfway point when Aura opened is no longer sent to Last.fm as a play unless you resume it.
- Pausing a song no longer switches Aura to another app that also has a paused song.
- Aura stays with the app that is already playing when a second one starts.
- One missed answer from a music app no longer ends the song or clears Now Playing.
- Songs stopped early keep their cover in History.

### Last.fm and backups

- Opening History no longer shows Last.fm as connected while plays are waiting for you to sign in again.
- Backups that contain a play without a title can be restored.
- Restoring a backup turns Last.fm off, and every page now shows that.

### Fixes to the window

- History no longer hides the sidebar when there are no plays yet.
- The message about a damaged database no longer covers the sidebar.
- Play times and counts are easier to read, and the Last.fm key fields in the setup guide are labelled for VoiceOver.
- Last.fm says "Sign-in needed" instead of "Authorization expired", which also appeared before anyone had signed in.
- Data settings no longer say history never leaves this Mac, since backups include it.

## 2.0.1 - 2026-12-26

### Reliability overhaul

- **History is no longer deleted at 5,000 plays.** Earlier versions removed the oldest play for each new one. Settings → Data can now find plays that only older database copies still hold and add them back.
- Stored covers are small thumbnails, which greatly reduces the size of the database.
- Scrobbles no longer give up after repeated outages. Connection problems and refused accounts pause the whole queue, and Pending Plays says why it is waiting and how to resume it.
- Quitting or restarting Aura mid-song, or pausing for a while, no longer loses the play or scrobbles it twice.
- A busy or frozen music player can no longer freeze Aura, and is no longer reported as missing permission. Spotify ads are not scrobbled.
- Aura detects music as soon as it opens. Before, it waited until its window or menu had been opened once, so a login launch with the window closed recorded nothing.
- Less work while music plays: views, widget and Discord update only when something changes, and the glow rests while you use another app.
- Private Mode never sends track details to Apple's catalog search.
- When Last.fm limits recent scrobbles to Pro API keys, History explains it and links to your profile, and Aura no longer marks the Last.fm connection as failed.
- Sidebar rows no longer slide under the Private Mode control in a short window.

### New look

- **Now Playing takes its colors from the album cover.** The cover and title are larger, and sharing with Discord and Last.fm is one line that opens for details.
- **With nothing playing, Now Playing shows your last song** instead of an empty page, plus today, the last 7 days and a shelf of recent covers.
- **History opens with your most played artist** and the covers of what you listened to, in the colors of that cover. Year in Review does the same.
- **A new menu bar panel** built around the cover, with switches for Discord, Last.fm and Private Mode, and today's listening.
- **Pending Plays shows covers**, and Status & Support is a plain list.
- Pages no longer use outlined boxes, icon tiles or all-caps labels.
- To use your chosen theme on every page instead, turn off Match album covers in Appearance settings.
- **A shorter sidebar.** Settings is one item, with its pages across the top.

### New

- **Clear play labels.** History says whether each play was Scrobbled, is Waiting, was Not accepted, or was Not scrobbled, with a short reason. Plays that earlier versions left marked as waiting are corrected.
- **Don't Scrobble.** Skip a song, an artist or a music app from Now Playing, History or Quick Open, and undo it in Last.fm settings.
- **History by date.** Pick any dates, a year, or a longer period. The listening chart follows the range, by day, week, month or year.
- **Year in review** with top artists, songs and albums, busiest day, longest streak, and a recap to copy.
- **Last.fm sign-in finishes by itself** after you approve Aura in the browser.
- **TIDAL works again on macOS 15.4 and later**, where Apple stopped answering Aura's old way of asking. It also survives a missed answer without ending the song.
- Songs flipped past in Apple Music stations count as skips, not listens, and a finished song no longer leaves an empty second entry.
- Samples from Demo Mode no longer stay in History after quitting.

### Removed

- The source-built iPhone companion, its CloudKit coordination, and their project, scripts and documentation. Aura is a Mac app. The code remains in Git history.

### Interface overhaul (Mac, menu bar, widget, website)

- One sidebar: Settings categories now sit in the dashboard sidebar as a collapsible group, System Settings style, instead of a second sidebar nested inside the Settings page. The ⌘, window uses native toolbar tabs over the same panes.
- Connections split into dedicated **Discord** and **Last.fm** settings pages. Discord settings open with a live preview and are grouped by text, timing, images, and link; Last.fm walks through setup as numbered steps.
- Now Playing drops the boxed hero: the whole page takes ambient light from the cover, the artwork carries the halo's sweeping glow while it plays, and a single "Where it's going" row shows player → Discord → Last.fm with a fix-it action on each stage.
- Every page opens with a large title; the toolbar keeps only controls. Quick Open moves into the toolbar and gains arrow-key navigation, grouped results, and hover selection.
- History uses one tab switcher (Overview, Insights, Activity, Last.fm). Overview sets the period's numbers as one band; Activity groups plays by day; the weekly recap reads as a sentence.
- Pending Plays, Status & Support, onboarding, the correction sheet, and the theme picker are rebuilt on shared components. Onboarding opens with "Let's give your music an aura." and folds startup and notifications into one step.
- The sidebar foot is a single Private Mode control; hidden sidebar pages are managed from Settings → General.
- The menu-bar panel follows Control Center: modules on the system material, round toggles for Discord, Last.fm, and Private Mode, and larger transport controls.
- The source-ready desktop widget gains a medium layout with an eyebrow and times, a "Live" badge, and on-brand private and empty states. It is not embedded in the shipping app; app-group signing prerequisites remain in `Documentation/WIDGET.md`.
- The website is redesigned around an animated CSS halo, a player → Discord → Last.fm story, a feature bento, and new screenshots of the current app.
- Content surfaces no longer use Liquid Glass; glass is reserved for controls. Only the one surface meant to draw the eye carries the tinted glow.

- Keep failed credential writes out of the active in-memory configuration, clear stale YouTube Music playback after companion failures, and honor Last.fm's requested retry delay.
- Try every Discord IPC socket slot so a stale socket cannot hide a running Discord instance.

- Update Sparkle to 2.10.0, including its macOS 27 delta-update fix, and refresh the CodeQL and GitHub release actions.
- Keep plays Last.fm refuses for a future timestamp or the daily scrobble limit in the retry queue. Filtered artists, filtered tracks, and timestamps that are already too old still stop.
- Show the Pending Plays recovery banner only when a play has stopped retrying, so a shared outage or rate limit does not ask someone to review Last.fm settings.

- Make Return run the first matching Quick Open command and Escape dismiss the palette.

- Improve dark-mode contrast for playback card headings, the demo banner, and hero controls.

- Standardize card spacing, status badges, symbol tiles, and screen insets across the Mac app.
- Align history and pending-play row details and remove unused legacy Mac views.
- Remove the unconditional iCloud theme-sync claim from Appearance settings; ordinary preview and ad-hoc builds do not have the required entitlement.
- Fill the content column consistently: Now Playing's activity log spans the row beneath the three status tiles instead of sitting in the first grid column, Status & Support's connection cards, help card, and technical details share one width, and the History summary and rhythm grids no longer stop two-thirds of the way across.
- Stop the Now Playing hero from stretching to the full window height when a real cover is loaded; the blurred backdrop now fills the card instead of sizing it.
- Keep the selected sidebar label legible when the window is inactive, give the Now Playing "More actions" menu the same button chrome as the transport controls, align the Settings heading with the form rows, and highlight the Quick Open row that Return will run.

### Accessibility

- VoiceOver can open the songs in Recently played. Before, the buttons did nothing.
- VoiceOver no longer calls every scrobbled play in History "selected", or reads "Album artwork unavailable" before each song.
- Listening by hour is read as hours and listens, Year in Review by month, and Listens over time by day, week or month.
- Quick Open says which result the arrow keys picked, and no longer reads each description twice.
- Escape closes the menu bar panel.
- Copy, Save and Show on Status & Support say what they act on.

### TIDAL

- The name of a TIDAL page, such as "Viral Hits - TIDAL", is no longer recorded as a song while music loads.

## 2.0.0 - 2026-09-07

### Rebrand: PresenceFM is now Aura

- Rename the app, its wordmark, bundle identifiers, Swift targets, Xcode project, and every user-facing string from **PresenceFM** to **Aura**. The tagline is now "Now playing, everywhere."
- Replace the spinning-disc mark with the Aura halo: a soft gradient ring with a small core. The brand motion signature is now a slow gradient sweep around that ring rather than a rotating disc, still one revolution every 12 seconds and still frozen in place under Reduce Motion.
- Replace the electric-blue/cyan palette with the Aura sweep — peach, blush, lilac, indigo — over violet-tinted neutrals. Status colors are now specified per appearance so body-size text clears WCAG AA on both the light and dark canvas.
- Rebuild surfaces on system materials with continuous rounding and tinted-glow elevation instead of flat fills and hairline borders, across the Mac app, the iPhone companion, and the website.
- Round every surface continuously, which `RoundedRectangle` and `.rect(cornerRadius:)` do not do by default. Chips, key caps, artwork thumbnails, and settings pills now come from named radius tokens instead of one-off literals, symbol tiles hold a constant corner-to-edge ratio so a menu-bar tile and a card tile read as the same shape, and circular artwork in the iPhone charts is an actual circle rather than a rounded rectangle at half its frame.
- Follow the chosen theme in the last places that ignored it: the appearance and theme pickers used the macOS system accent rather than Aura's own, the appearance previews showed a fixed navy window instead of the palettes being assigned, the scrobble-eligibility bar was untinted, and the "scrobbling now" badge was pinned to indigo on every theme.
- Move the iPhone app's status colors onto the measured brand palette instead of system `.green` / `.orange` / `.red`, and give the two review lists the same swipe-action tints.
- Brand the source-ready desktop widget with the halo mark and a sweep-filled progress bar, plus a mono halo for accented and vibrant rendering modes. The widget is not embedded in ad-hoc releases while it awaits the app-group signing prerequisites in `Documentation/WIDGET.md`.
- Ship PNG forms of every mark in `brand/Exports/`, add a full-bleed `touch-icon` for platform-masked home-screen and browser icons, and give the website PNG favicons, an Apple touch icon, and a web manifest.
- Stop shipping raster brand art the app never loads. The apps draw the halo natively, while the unembedded widget source does the same, so the exports, iconset, and duplicate icon moved to `brand/`, taking the resource bundle from 6.6 MB to 28 KB and the disk image from 8.7 MB to 4.6 MB.
- Type-check the widget extension source in CI, which nothing did while it waits on those signing prerequisites.
- Carry existing data forward automatically on first launch. The listening store migrates from `PresenceFM/PresenceFM.store` to `Aura/Aura.store`, saved Last.fm and Discord credentials migrate from `PresenceFM/credentials.json`, the iPhone companion adopts its Keychain items from the previous service name, and `.presencefmbackup` files remain restorable.

- Add filtering, search, and bulk recovery to the Mac pending-plays queue: switch between all, automatically retrying, and blocked plays; search queued title, artist, and album; retry every pending play at once after an outage; and remove blocked plays in one step without touching plays that are still retrying.
- Tell people when the Mac queue will next retry on its own, and offer a direct jump to the plays that need a correction.
- Move scrobble-capture titles, symbols, tone, and recovery button copy into `AuraCore` so the Mac and iPhone apps describe identical situations identically, replacing per-app tables that had already drifted.
- Give the iPhone scrobble history a search field with a match count, and a distinct no-match state that explains more history can be pulled in.
- Separate "re-scan recently played music" from "open Settings" as capture recovery actions, and send denied Apple Music access to iOS Settings instead of a prompt iOS will not show again.
- Read scrobble status cards as one VoiceOver statement instead of four fragments, and keep recent-activity rows attached to the play they describe rather than to their position in the list.

- Refresh both apps' layout: give the Mac pending-plays queue a summary header and per-play state, artist, timing, and action structure; fix sidebar and settings selection contrast so selected labels stay legible in every theme; and rebuild the iPhone onboarding, scrobble list, past-play picker, and settings on a shared card, spacing, and status-pill system that matches the Mac design tokens.
- Import every page of recently played songs exposed by MusicKit into an iPhone review inbox, with individual selection, Select All, and explicit submission to Last.fm while retaining duplicate protection.
- Add a shared scrobble-confidence model across Mac and iPhone, with live eligibility progress, plain-language queued/submitted/excluded states, a single recovery action, and recent capture explanations.
- End iPhone onboarding with a live readiness check and explain that normal iOS background suspension can delay observation without presenting it as an app failure.
- Move iOS Last.fm API credentials into first-launch onboarding and store them in the device Keychain instead of requiring compile-time secrets.
- Support free Apple personal-team installation with a local-only default build that does not require CloudKit or push-notification entitlements.
- Add the branded iOS app icon, keep onboarding active until Last.fm authorization completes, and prevent premature Music reconciliation from producing startup errors.
- Apply the blue/cyan adaptive theme across iOS, support both Last.fm callback return and manual authorization completion, and verify iOS branding and simulator builds in CI.
- Recenter the iPhone app on live Last.fm history and recent scrobbles while Apple Music capture runs quietly, with pull-to-refresh, artwork, safer local-ledger recovery, and nonblocking passive-capture health.
- Simplify the connected iPhone experience to one focused scrobble-history screen, removing internal capture and review tabs from the main interface.

## 1.1.0 - 2026-08-20

- Add a source-built iPhone companion for evidence-based Apple Music scrobbling, durable offline queues, review of uncertain listens, and private CloudKit coordination with the Mac.
- Share deterministic listen eligibility, evidence, merge, and submission rules between the macOS and iOS apps through `AuraCore`.
- Keep personal Last.fm credentials, Apple signing settings, bundle identifiers, and CloudKit containers in ignored local configuration, backed by repository secret scanning and build-time validation.

- Improve Discord album-cover reliability by accepting exact song/artist catalog matches across single, EP, deluxe, and album metadata changes; retry transient catalog misses; preserve signed provider thumbnail URLs; and send supported image URLs directly to Discord without a third-party proxy.

### 1.1.0-beta.2 - 2026-08-20

- Move the website and Discord platform-badge URLs to the canonical Vercel deployment.
- Replace third-party demonstration cover art with owned Aura artwork and fictional metadata.
- Add public contributor templates, dependency updates, pinned Actions, and repository security guidance.
- Bound queue-capacity tests so CI validates hard limits without quadratic test runtimes.

### 1.1.0-beta.1 - 2026-08-20

- Improve Discord Rich Presence cover art: proxy external artwork through a stable image CDN, broaden Apple catalog matching, and upgrade insecure/HTTP artwork URLs.
- Host updated platform badges (including the current Apple Music mark) on the project site for reliable Discord small-image loading.
- Refresh the marketing website for v1.1 with production vs pre-release download channels.
- Ship distinct GitHub release channels: production tags (`v1.1.0`) publish Latest + Sparkle appcast; pre-release tags (`v1.1.0-beta.N`, `v1.1.0-rc.N`) mark Pre-release without touching the production feed.
- Fix preview CI to package a real DMG artifact instead of noisy draft releases per commit.
- Polish menu bar control center, themes, listening history tools, and status presentation.
- Add a preview CI build workflow for preview branches and PRs.
- Prepare packaging and verification steps for v1.1, including DMG packaging checks.
- Bump VERSION to 1.1.0 and surface it to CI.
- Collect UI/UX and backend improvement items for v1.1 planning.

## 1.0.0 - Unreleased

- Add signed in-app updates with manual checks, automatic check/download preferences, and a GitHub Releases appcast generated by the release workflow.
- Organize Settings into General, Sharing, Players, Data, and Advanced categories so integrations and maintenance controls are easier to find.
- Let returning users close onboarding without completing it, and preload their current player, integration, and launch preferences so rerunning the tour cannot silently reset configuration.
- Make Now Playing and insight cards adapt cleanly to narrower windows, improve playback progress announcements, and keep recovery buttons independently reachable by keyboard and VoiceOver.
- Clarify Listening History with an explicit early-skip definition, a consistently labeled seven-day activity chart, and honest “No prior data” comparisons.
- Reduce playback polling to once per second and avoid publishing unchanged service status, preventing redundant SwiftUI invalidation and integration-health writes.
- Bound persistence-retention fetches and reuse decoded current artwork, reducing memory and CPU churn during long playback sessions.
- Let users reorder playback-provider priority while retaining an actively playing source, and persist a repaired complete order across relaunches.
- Add a metadata-free release-verification snapshot with environment, service-health, poll-latency, queue, history, diagnostics, health-history, and artwork-cache counts.
- Add Shortcuts actions to start or end Private Mode, check privacy status, and open the Aura dashboard, including verified App Intents package metadata.
- Let rejected scrobbles be corrected and retried without changing their original listen time or duplicate protection.
- Advance playback progress locally between provider polls, limit VoiceOver progress-value changes to 15-second intervals, and enforce a tested narrow dashboard minimum.
- Add a credential-free Demo Mode with a one-command launch and dashboard controls that exercise the real playback, eligibility, and local-history pipeline while visibly pausing Discord and Last.fm publishing.
- Remove synthetic listening-history records when Demo Mode ends while preserving every real listen, and prevent the outgoing demo track from being reinserted during the provider handoff.
- Add Apple Music Radio metadata to Now Playing, Discord presence, local insights, and Last.fm; use the normal duration threshold or a 30-second observed fallback, omit radio duration, and mark radio scrobbles as not chosen by the user while continuing to exclude unsupported live streams.
- Stop treating every unfinished or transiently unavailable track as skipped; recover brief provider gaps, credit an already-playing song's observed position, and distinguish listened radio, true track replacements, and interrupted sessions.
- Add OpenAI Build Week judge instructions, Codex/GPT-5.6 implementation notes, and an under-three-minute demo script.
- Establish `VERSION` as the source for local and CI package metadata and prepare the app, package verification, and DMG pipeline for 1.0.0.
- Add keyboard shortcuts for every dashboard destination and Private Mode while reusing the existing dashboard window.
- Add confirmation and recovery context before queued-scrobble removal or Last.fm disconnection.
- Improve onboarding keyboard behavior and expose the current step clearly to VoiceOver.
- Align onboarding, listening-history, README, and brand-guide language with the full multi-provider app.
- Make timed Private Mode expiration coverage deterministic in optimized release-mode test runs.
- Preserve the outgoing track's cover artwork when a track change finalizes its listening-history record, and safely backfill matching older blank rows when that track is played again.
- Add website integrity checks, GitHub Pages deployment, release-candidate messaging, durable documentation links, social metadata, sitemap, and visible keyboard focus.
- Record the remaining manual compatibility, provider, accessibility, privacy, and soak-test gates without presenting them as completed.
- Expand the menu-bar window into a control center with sharing toggles, independent recovery actions, Discord profile switching, Private Mode, and a weekly listening snapshot.
- Add durable built-in and custom Discord presence profiles without changing the external Discord protocol.
- Add a copyable seven-day listening recap with listens, minutes, artists, favorites, platform, and busiest-day highlights.
- Add Last.fm exclusion rules for artists, albums, title terms, and playback platforms while preserving local history and Discord sharing.
- Add passphrase-protected AES-256-GCM backups for entitled iCloud Drive builds, with authenticated restore and clear capability errors.
- Prepare a privacy-aware macOS WidgetKit extension and shared snapshot timeline; distribution remains gated on the Aura app-group entitlement.

## 0.4.0 - 2026-07-12

- Add deterministic multi-provider coordination, selectable playback providers, shared operational limits, and bounded local integration-health history.
- Add explicit, versioned SwiftData migration with legacy-store copying, two physical rollback backups, failed-store preservation, non-crashing recovery, bounded diagnostics and scrobble queues, and surfaced persistence failures.
- Add 7-, 30-, and 90-day comparisons, top tracks and albums, hourly listening, platform summaries, and a documented CSV v1 export.
- Add validated, credential-free Aura backup and transactional restore with automatic rollback backups.
- Improve onboarding, VoiceOver status summaries, and keyboard-accessible queue recovery actions.
- Ship releases as a branded drag-to-Applications DMG.
- Add Spotify desktop playback detection, YouTube Music playback through YTMDesktop 2's local Companion Server, and best-effort TIDAL playback through macOS Now Playing metadata.
- Add platform-aware links and Discord assets for every supported playback provider.
- Add configurable Discord presence lines, button label, timer, link, and small image;
  replace the Apple-Music-specific album-art tooltip with neutral copy.
- Fix Last.fm reconnection overwriting an active session key, and validate that Last.fm
  actually accepted each scrobble before removing it from the retry queue.
- Add GitHub issue forms, repository labels, and automatic pull-request size labels.
- Add pull-request CI and strict app/DMG packaging verification, including SwiftPM
  resource, metadata, signature, and entitlement checks.
- Add a copyable privacy-redacted support report to Diagnostics and correct the
  packaged app's runtime version display.
- Add a clear white drag arrow to the branded DMG and enrich Discord presence
  with track progress, contextual artwork hover text, platform badges, bounded
  fields, and platform-aware fallbacks.

## 0.3.0 - 2026-07-12

- Added a private Listening History dashboard with search, period and outcome filters.
- Added local listening totals, listening time, top artists, and a seven-day activity chart.
- Added CSV export, clear-history controls, and configurable 30-day, 90-day, one-year, or unlimited retention.
- Increased the bounded local activity history from 200 to 5,000 records.
- Bundled Discord application ID `1525555974390153346` for development and packaged builds.
- Added locally cached Apple Music artwork and richer now-playing layouts in the dashboard and menu bar.
- Added playback timing, scrobble eligibility progress, clearer queue states, and searchable recent activity.
- Made integration preferences update Discord and Last.fm immediately.
- Added scheduled Private Mode expiration with automatic Discord presence recovery.
- Added deduplicated recovery notifications for Music permission, Last.fm authorization, and stuck scrobbles.
- Added direct recovery actions for Automation permission, Discord reconnection, Last.fm reauthorization, and queue retries.
- Added a responsive, dependency-free project website and canonical brand asset set.
- Added conditional Developer ID signing and Apple notarization to tagged release builds.
- Reduced song-change latency for the dashboard, Discord presence, and Last.fm now-playing updates.
- Made artwork transitions clear stale covers immediately, retry Apple Music artwork, and fall back to Apple-hosted catalog artwork.
- Added dynamic album artwork to Discord Rich Presence with the Aura mark as an immediate fallback.
- Removed Keychain access entirely to eliminate password prompts in unsigned and ad-hoc signed builds; Last.fm credentials now live in an owner-only local file.
- Made packaging fall back to ad-hoc signing when no Apple signing identity is available, so releases do not require a paid developer account.
- Prevented overlapping queue drains from submitting the same Last.fm scrobble more than once.
- Updated the project website with the current version, release highlights, and an on-page changelog.

## 0.1.0

- Apple Music playback monitoring on macOS 15 and later.
- Discord Rich Presence and Last.fm now-playing/scrobbling.
- Private mode, persistent offline queue, diagnostics, onboarding, and unsigned release packaging.
