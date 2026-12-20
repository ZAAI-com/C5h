# Local agent history

Open **Data Collection** from the sidebar or Settings. The conversation archive starts off. Before enabling it, review the categories and excluded directories. Full collection can preserve private source code, prompts, tool results and documents after the agent removes them. Text and attachments may contain secrets you pasted into a session.

## Set up collection

1. Choose a Claude or Codex profile and select **Preview files**. This walks local directories and shows the file count and uncompressed size.
2. Select **All profiles**, enable data collection, review the categories and choose **Save settings**. Enabled categories default to all. The default retention period is forever and there is no default content size cap.
3. Choose a profile for more restrictive settings. Global restrictions take precedence. Choose **Use global settings** to remove a profile override.
4. Use **Scan now** to check local files. The app and helper also run incremental scans. Open **History** to read the results. **Analytics** shows usage, limits and spending.

Existing live quota checks continue until you configure collection. Saving a paused global policy also pauses those checks. Pausing history leaves existing data and scheduled commands in place. Live-only collection starts from the time you save that setting. Turning archive scanning back on makes earlier retained files eligible again.

## What C5h can recover

| Source | Archive scan | Live collection |
|---|---|---|
| Claude Code | Transcripts under `projects/`, subagents, linked tool results, tasks, available file history and supplementary prompt history | File changes, guarded usage checks, optional hooks, status line and telemetry |
| Codex | Active and archived rollout files, recorded token and quota events, supplementary prompt history | File changes, app-server identity, quota, plan and supported token summaries |
| C5h | Existing local usage snapshots, schedules and command records remain available in their existing views | Verified scheduled runs and their usage windows |

The default roots are `~/.claude` and `~/.codex`. C5h honors configured `CLAUDE_CONFIG_DIR` and `CODEX_HOME` roots. The file watcher follows changes within each profile. The app and helper reconcile every five minutes and check file boundaries daily. Large external artifacts above 128 MiB are skipped. Unlinked files are outside the archive. Linked auxiliary files without reliable project attribution are skipped when exclusions are set.

**Check active and archived Codex threads** asks the local app server to list stored threads and read additional conversations without resuming them. **Refresh live data** checks the account and available usage summaries. CLI support and login type affect availability. Local file scans never launch an agent. Interactive Claude usage probes can consume quota and use the existing window safeguards.

Earlier conversations that a provider has already deleted cannot generally be recovered. The source panel shows coverage and skipped records. File-based collection continues while either the app or the background helper is running.

## Accounts and scheduling

Choose **Connect another account** and select a dedicated CLI configuration folder. Use the profile's sign-in action for a new folder, or verify its existing login. Some CLI versions require finishing login in a terminal. The agent must expose an identifiable account to use scheduled execution. C5h verifies the login before starting a command and blocks it if the identity changes or cannot be resolved. API-key-only Codex profiles without a user identity can still supply local history.

Pick an account in a day column header before planning a window, or use the verified profile's scheduling section to specify the prompt, time and project. The week toolbar switches account views. Extra profiles have isolated live window databases. Before starting a planned window, C5h checks for a locally recorded window that is already active. A conflict blocks execution without an additional quota probe. Scheduled instructions and working directories are stored in the scheduling database. Running a scheduled prompt sends it to the selected agent as usual.

When upgrading, a matching unique historical login can take ownership of pending default schedules. Ambiguous pending schedules wait for assignment in Data Collection. Historical sessions remain **Unassigned** until verified through a C5h run or assigned by the user. Use History filters to select a profile, project or time period, then assign matching sessions. Assignments apply to the entire session.

## Optional Claude inputs

The app does not rewrite Claude Code settings. Enable passive input on a profile to see its helper command. Use it as an additional command hook or send a copy of the JSON received by your status line to its standard input. The helper does not print content. Preserve any existing status line output.

The optional OpenTelemetry receiver requires the background helper. Enable it per Claude profile and save. Use the displayed loopback endpoint as `OTEL_EXPORTER_OTLP_ENDPOINT` with `OTEL_EXPORTER_OTLP_PROTOCOL=http/json`, `CLAUDE_CODE_ENABLE_TELEMETRY=1`, `OTEL_METRICS_EXPORTER=otlp` and `OTEL_LOGS_EXPORTER=otlp` for that profile. The receiver accepts selected metrics and events with session IDs. It ignores prompt content, personal attributes and unsupported signals. It stops accepting data when project exclusions are active because the metrics may lack project evidence. The endpoint is local to this Mac. Avoid sharing its profile-specific URL. See [Claude Code monitoring](https://code.claude.com/docs/en/monitoring-usage).

## Understanding totals

Local token totals come from stored transcript events. Cache, reasoning and input counts can overlap. Provider summaries, live telemetry and session totals are presented separately. A missing metric is unknown. A date without a reading may be a gap. Limit forecasts require two rising readings inside one active window and are estimates.

Record expenses, discounts and credit purchases in **Analytics > Spending**. Dates on recurring entries indicate charge dates and an optional exclusive end. Amounts in different currencies remain separate. API-equivalent estimates use the latest user-entered price effective at the event time for the exact model ID. Estimates omit unpriced usage. They do not measure cash savings.

## Storage, export and deletion

The app keeps structured data under `~/Library/Application Support/C5h`. Message and tool content is compressed and encrypted with AES-GCM. Small encrypted blobs live in SQLite and larger ones in `Archive/`. The key lives in the login Keychain. Project paths, profile names, timestamps, model and tool names, counters, pricing and scheduling records are local database metadata. The global archive size cap counts encrypted content bytes across profiles. A tighter profile cap counts just that profile's content. It does not cap the entire application directory. Keep the Keychain key available to both the app and helper. A database copy alone cannot recover the content.

Use the History action menu to export or permanently delete matching events. Select a single session to narrow the action. Text search requires selecting a session before acting. Date and category filters still apply. JSON and CSV exports are plaintext. The encrypted export is a JSON array of Base64-encoded AES-GCM combined boxes, each containing one UTF-8 JSON event. Save the separate Base64 key when shown. An independent reader can decode each box using CryptoKit's `AES.GCM.SealedBox(combined:)` and `AES.GCM.open`.

Deletion removes matching archive rows and unreferenced encrypted content. Event identifiers remain as exclusions to prevent the same events from returning on rescan. Original CLI files, independent backups, live scheduling records and manual charges are separate. Debug bundles contain an allowlisted app and OS manifest. They exclude the database, raw logs and archive.
