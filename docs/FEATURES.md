# Recall features

What Recall does today, what you must turn on yourself, and what it does not do. Each section has a task you can follow and the result you should see. The [README](../README.md) has every option. For a guided first hour, see [First run](first-run.md).

Labels used below:

- **On by default**: works after install and the permission it needs.
- **Opt-in**: off until you turn it on.
- **Limited**: works, with a known gap listed in the README's "Known limits".

## Requirements

| | |
| --- | --- |
| Mac | Apple Silicon. Intel Macs are not supported. |
| macOS to run | 14 or newer. Meaning search needs macOS 15 or newer; on macOS 14 search is keyword only. |
| To build | macOS 15.6 or newer with a compatible Xcode 26 or newer (Swift 6.2). To install a source build, run `scripts/install.sh`. |
| Permissions | Accessibility, Screen & System Audio Recording and Microphone. Calendar is optional for meeting suggestions. Each one is optional, and a missing one turns off only its part. |
| Network | None for recording or search. Speech and meaning models download once from Hugging Face, with no account. |

Two tiers set the defaults. `auto` picks light under 16 GB of memory and heavy otherwise. The light tier has not been measured on the small Macs it is meant for.

## Privacy boundaries

Your history stays on the Mac by default. Recall encrypts the database and media. Settings and status files are stored separately. Exports, a connected AI app, or an optional Google Drive backup can take data off the Mac. Recording and local search require no Recall account.

| Boundary | Default |
| --- | --- |
| Database | SQLCipher, encrypted with a random 256-bit key in your login Keychain |
| Audio and video files | Encrypted with a second Keychain key before they touch the disk |
| Password managers, Keychain Access, some banking and health sites | Excluded by default. Add your own in **Settings… > Never Recorded** |
| Private browser windows | Recall checks window titles. It can miss a private window. Only Chrome Incognito was checked on a real Mac. Edge and Brave were checked once on a cloud Mac |
| Browser page whose address Recall cannot read | Skipped, because it cannot be checked against blocked sites |
| Password fields | Recall tries to exclude them. Visible text in a video frame can still reveal private information |
| Recall’s own windows | Left out unless you choose While Marking or Always in **Settings… > Recording**. Menus, dialogs, approvals, Never Recorded, Cloud AI Apps and Remote MCP are always left out |
| Card numbers, PINs, API keys, private keys, passwords in text | Recognized patterns are masked as `[REDACTED:...]` in screen text and transcripts |
| Local server | Off. When on, it listens on `127.0.0.1` only and needs a token |
| Screen lock, screensaver, another user | Capture stops. Display sleep alone can leave the microphone recording |

Limits you should know before you rely on it:

- Video cannot be masked. A secret visible in an app that is not excluded ends up in the video. Exclude the app or pause first.
- A connected AI app can send what Recall returns, including screen text and transcripts, to its model provider.
- A Time Machine backup holds both the encrypted database and the login Keychain with its key.
- After a delete, older copies can remain in SSD blocks, APFS snapshots and backups. They stay encrypted.

## Capture

**On by default** once you start recording. Check that Recall is paused when it first opens, then choose **Start recording** when ready.

| Source | What is saved | Needs |
| --- | --- | --- |
| Screen text | App, window title, text and page address of the front window, about every 2 seconds, only when something changed | Accessibility |
| Microphone | Stretches with speech, in encrypted chunks of about 30 seconds. Silence is not saved. Turn it off in **Settings… > Calls & Sound > Record Microphone** | Microphone |
| System audio | Manual Call Mode or one supported meeting app during a detected call. Saved separately from the microphone | Screen & System Audio Recording |
| Screen video | Encrypted HEVC video per display, by default when the picture changes | Screen & System Audio Recording |

- Call mode is **opt-in**. Use `recall call-mode on` or **Settings… > Calls & Sound**. Locking the screen turns it off.
- **Meeting notes are opt-in per app** on macOS 14.2 or later. In **Settings… > Calls & Sound**, choose **Ask me** for Teams, Webex, Zoom or Google Meet in Chrome and Safari. Teams, Webex and Zoom can add their app's sound after confirmation. Zoom and Google Meet ask every time. Zoom uses only the microphone transcript until the call is confirmed. Google Meet uses only the microphone if private windows are left out, which is the default. If they are recorded, it records every tab in that browser during the call, private windows too, and another call in that browser can keep it going. Ask for consent. Unclear signals can stop notes early.
- After a call, **Review Last Meeting…** shows one page of notes with timestamped quotes under headings, checkboxes for to-dos and room for your own text. **Fill From Calendar…** is optional. Invited names do not identify speakers. Recall asks before closing with edits you have not copied. When the Mac locks, sleeps, starts the screensaver or turns its screen off, the page closes and those edits come back after you unlock. [Meeting notes and privacy](../README.md#meeting-notes) explains what the two copy buttons include.
- To keep screen text without video, turn off **Settings… > Recording > Save Screen Video**. This does not affect microphone or system audio.
- **Limited**: while a browser window's title changes all the time, such as a countdown on a page, most pictures of that screen are skipped, and of your other screens too if that window is in front. In other apps this happens when the words in a title keep changing. Common spinner signs and changing numbers there usually cost no pictures, and neither do dots growing after a word in common terminals. In every app, some of the window's text can be missing, even when only a spinner moves. In a browser, this can also stop system sound, calls included.
- **Limited**: music, games and video without speech are not saved, quiet speech can be missed, and system audio reaches transcripts 2 to 4 seconds late.

Task: check what Recall is doing.

```sh
recall status
```

Expected: the data folder, the moment count and what the app is doing. A missing permission is named, for example "Visual record: needs Screen Recording permission".

**Recording • No Microphone** means that no microphone is connected. Recall uses one by itself once you connect it. If you see **Recording Limited**, open **Settings → Status**. After ten seconds without microphone buffers or usable samples, the next status check can flag missing input. Check **System Settings → Sound → Input** on your Mac. Silent samples still count as input. A missing transcript alone does not mean the microphone stopped.

### Screen video options

**Steady Video Sampling** aims for one frame per second per display, including pointer movement. It can use more storage. A recording gap can mean a moment is unavailable.

**Keep Browser Video Without an Address** may save a site you excluded when the address cannot be checked. Those frames stay local and cannot be exported or shared with AI. Either trial can save a time and a broad reason for a skipped picture in encrypted coverage. Both start off.

## Pause, delete and Quit

| Action | How | What happens to recent data |
| --- | --- | --- |
| Pause | **Pause Recording**, `recall pause`, or Control-Option-Command-R (pauses for 1 hour) | Stops all capture within about a second. Drops unfinished video, open audio and audio from the last minute still waiting for transcription. Older audio stays and is transcribed later. Already transcribed history stays |
| Timed pause | **Pause For** 15 minutes or 1 hour | Resumes on its own, even after a restart |
| Delete recent | **Delete Recent** (last 5 or 15 minutes, 1 hour, 24 hours) or preview with `recall delete --last 15m` | The menu asks before deleting text, transcripts, audio, video and vectors in that range. The command shown here only previews the deletion. |
| Quit the app | **Quit Recall** or `recall quit --app-only` | Saves work and exits. Screen image sessions end. Standalone text connections can still answer. |
| Quit and close connections | **Quit & Close AI Connections** or `recall quit` | Also asks this data folder’s registered AI helpers to close. Chat apps stay open. The command waits up to 20 seconds for the app. Older helpers can require a manual reconnect. |

Preview the scope before deleting anything. Deleting an interval affects all activity in that range. It can also remove an entire recording that only partly overlaps it, as well as older database upgrade backups from outside the interval.

```sh
recall delete --last 5m
```

The preview exits with an error and deletes nothing. Only add `--yes` if the entire interval can be removed. If the app cannot confirm the deletion, read [Delete recent history](../README.md#delete-recent-history) before relying on the result.

Old data is removed automatically: audio after 30 days, video after 7 (light) or 14 (heavy) days, screen text, transcripts and pins after 90 days. **Pin This Window** marks a moment, but it doesn't keep it longer. `recall retention run --dry-run` shows what would go.

## Find an earlier moment

All of these work with the local server off, except the search page.

| Way | Start it | Good for |
| --- | --- | --- |
| Search panel | **Search Recall…** or Option-F by default. Choose your shortcut in **Settings… > Shortcuts** | Typing words you saw or heard, then opening the moment, copying its text (Command-C) or showing it in its Timeline (Command-R) |
| Replay | **Replay Last 30 Seconds** or Option-Command-R inside Search | The last 30 seconds, 5 minutes or hour |
| Terminal | `recall search` | Filters, scripts and JSON |
| Still image | `recall frame --at "<time>" --out frame.png` | The screen at a search hit's time |
| Search page | `recall ui` (needs the local server) | A browser view with frames and nearby speech |

Search runs by words and, once the meaning model is downloaded, by meaning. Before that it runs keyword only and says why.

Task: find a phrase you saw today and see the screen at that time.

```sh
recall search "quarterly budget" --since today
recall frame --at "2026-12-18 14:03:05" --out frame.png
```

Use the time from your own search result. Expected: each result shows its kind, time, and app, window and address, or the speaker. The PNG is readable by you only.

In the search panel and Replay, sound starts muted. Recall says which recording streams would pause and waits for **Play Sound**. Speech appears in Replay only after it is transcribed. Frames can take a few minutes to appear.

## Transcripts

**On by default** for recorded audio. Parakeet turns English speech into text on the Mac. New transcripts number voice groups from "Speaker 1" separately on the microphone and system audio. The numbers reset when the app restarts. Unmatched speech keeps its words without a speaker label. The first voice can belong to anyone near the microphone.

```sh
recall transcript                          # the last 30 minutes
recall transcript --since 2h --speaker "Speaker 1"
recall transcript --since 2h --speaker Me  # only rows already labelled Me
recall transcribe meeting.m4a              # any audio file, with speaker labels
```

- **Opt-in**: `"audio": {"multilingual": true}` switches to a model for 25 European languages, weaker in English.
- If the Mac is offline before the model has downloaded, audio stays saved and Recall tries again by itself while recording. `recall transcribe --pending` also catches up.

## AI apps and MCP

**Opt-in.** Recall's MCP server, `recall mcp`, gives an assistant read-only access to your history through ten tools, including `get_current_context`, `search`, the optional `ask` and `get_transcript`. The assistant starts it; the menu bar server can stay off.

| Client | Connect |
| --- | --- |
| Claude Code | **Connect** in the welcome window, or `/Applications/Recall.app/Contents/MacOS/recall connect` |
| Claude Desktop and Codex | **Settings… > AI Apps on This Mac > Manage Codex and Claude Desktop…** |
| Codex from Terminal | `/Applications/Recall.app/Contents/MacOS/recall connect --client codex` |

- `recall connect` also adds a Claude Code SessionStart hook. The prompt hook is **opt-in** with `--prompt-hook`.
- **Settings… > AI Apps on This Mac > Copy Context for Claude** copies a short context note for any chat, with no MCP needed.
- **Hide [app] from AI** in the menu keeps an app's screens out of AI answers. **For 15 Minutes**, **For 1 Hour** and **Until Tomorrow** hide only what Recall saves during that time. AI apps can still find what was saved before, including a page that was already open. **Always** hides old and new screens for as long as it's on. Transcripts of speech aren't hidden. Recording continues. **Settings → Hidden from AI → Add App…** does the same for any other app.
- Screen images don’t reach AI apps yet. AI apps get text only until a later update, and what you allow now takes effect then. Screen images are **opt-in**. Use a signed build of Recall and a supported signed launcher. Ad hoc builds cannot share images. Start with the [visual setup](../README.md#request-a-still-or-close-up-from-codex). Existing setups keep per-request review without a pairing code.
- **Allow Full Access** lets every session with that setup and signed launcher request up to three eligible stills or a close-up without a popup. Raw pixels may include secrets. Other launchers cannot use the same setup while that grant is active. **Ask Before Sharing** returns to per-request review and keeps the setup. **Turn Off Images** removes the setup and its grant, so images need a new setup. Ending one session leaves other sessions and the saved grant alone.
- An app with full access can ask to check Recall image access. It gets a generated test card with no recording on it and confirms the digits it reads. The row shows the result. The status itself is checked on the Mac and sends nothing.
- The separate visual server has text tools too. Screen text, transcripts and shared images may reach the model provider. A user-wide setup can be used across projects.

Task: check that the assistant reached Recall.

```sh
recall status --claude
```

Expected: the assistant that last started `recall mcp`, when, and today's count of tool calls and bytes sent. No text, titles or queries are kept for this.

### Review a test with your coding agent

**Optional prototype.** In **Settings → Shortcuts → Context time marker**, enable the marker for this launch. Choose **Single Tap** or **Double Tap** (the default). Use the selected Fn gesture before and after a test, then paste into a connected chat with Command-V. Only the command and its UTC bounds are copied. The menu also provides manual marking controls. The marker never starts recording. With image sharing and a video trial on, it can save an overlapping video segment early, including frames before and after the marked interval. Pausing leaves saved segments intact. Quitting keeps your gesture choice. A mark that is still open goes on after Recall starts again, for up to 12 hours.

If marking is unavailable, check the message in **Settings → Shortcuts**. A recording can be active while macOS has yet to confirm that the session is unlocked. If Recall asks for that check, leave it open through the next normal lock and unlock. When keyboard monitoring fails, retry the selected gesture in Settings or use **Start Marking** and **Stop and Copy**. [Try a first mark](first-run.md#try-a-time-marker-optional).

Try a change while Recall is recording. Use a harmless example, such as changing the paper finish in a test order. With everyone’s permission, say which parts worked and what you expected. Recall needs Accessibility for window text and microphone access for your own speech.

To check your last remark, ask **“You got that?”** in the connected agent’s chat while testing. Look for a specific new detail and its time. If the transcript has not arrived, the agent should say it cannot verify the remark yet. A microphone transcript can include other people or sound in the room. It does not identify you. This question goes to your agent. Recall does not listen for a wake word. If the remark is missing, let the clip finish processing and ask “Did that come through?” in the same conversation. The agent should check the original time window.

A connected agent may send the text it retrieves to its model provider. Once the transcript is ready, type or dictate “**Recall context**” in the agent’s chat about that change. The agent can compare the screen text with what you said, keep what worked and draft a bug report with the evidence and any gaps. You decide whether to file it or change the code.

After a fix, repeat the test. Wait for the new transcript and ask “**Recall context**” again in chat. Check that the agent cites the new test. If there are several, name the app or give a time range. If you never tried a new order, it should leave that case unverified. See [agent setup and alternate prompts](../README.md#review-a-change-with-your-agent) if the agent needs more detail.

## Local server

**Opt-in.** **Settings… > Developer > Local Server** or `recall server on`. It serves a REST API and MCP over HTTP on `127.0.0.1:3939`, with a bearer token. Requests from web pages are refused, except Recall's own search page and origins you add to `server.allowedOrigins`. The only write is `POST /v1/control`, which can pause or turn call mode on or off.

## Storage

**On by default.** Data lives in `~/Library/Application Support/Recall`, readable by you only.

- The default budget is 50 GB (heavy) or 20 GB (light), and less on a Mac short of free space. Over budget, the oldest video goes first, then audio. The last 24 hours are never deleted for the budget. Text goes only with `storage.deleteOldTextWhenFull`. Recording never stops because of the budget.
- `recall status` shows each store's size, growth and days left.
- **Ended**: the older Google Drive archive of old video and audio can't be turned on any more. If an earlier build left it on, Recall sends nothing there and deletes no recordings, text or database copies by age or space until you turn it off in Settings.
- **Opt-in, Limited**: Back Up Everything is experimental. It sends an encrypted copy of the database, some settings, video and audio to a hidden folder in your Google Drive, so you can restore on a new Mac with that Google account and a recovery code. It is off until you connect Google Drive and save the code. A source build needs your own Google OAuth client. It only copies: this backup removes nothing from this Mac, and what is deleted here is deleted from this backup too. After a restore, keep your old Mac until you've checked the new one and Settings says the new Mac has its own complete backup. Let the old Mac finish sending, then turn off Open at Login and quit Recall there. If you delete something while Recall can't reach Google Drive and lose the Mac before it can again, a restore can bring it back.

## Export

Recall has no command that exports your whole history. These export one piece at a time, and their output is not encrypted:

| What | Command |
| --- | --- |
| One audio clip | `recall audio export <id> --out clip.m4a` |
| One screen frame | `recall frame --at <time> --out frame.png` |
| Search results | `recall search <words> --json` |
| A transcript of an audio file | `recall transcribe <file> --json` |
| A short local review page | `recall feedback preview --from <time> --at <time> --until <time>`, at most 15 seconds, to standard output |

For a feedback preview, use UTC timestamps such as `2026-01-02T15:04:05Z` and include `--display` if more than one display was recorded. Protect exports as you would the original and delete them when done.

## Update

### Upgrading from source

Copies you build yourself have no update feed. Build an update from a new extracted archive or an updated checkout with `scripts/install.sh --update`. Read the [upgrade instructions](../README.md#upgrade) before changing versions. A connection can stay open when both builds carry matching database layout stamps. Builds without stamps can require closing the connection first.

### Background updates

The signed download has background updates. Copies you build yourself don’t. The user can choose manual checks, daily checks that ask before installing, or automatic installation under **Settings… > Startup & Updates**. Automatic checks and installs start off. A pending restart waits for work such as a call or an active client request. Screen image sessions need to reconnect after restart.

In the signed download, **Update Now** in the menu checks, downloads and installs the newest release in one step. Recall waits for the same safe moment, shows **Restarting** for 10 seconds, then restarts. **Cancel Update** stops it until then. **Check for Updates…** still opens the standard update window with release notes. An agent can run `recall update-now` when you ask it to. That request also waits until you take a short break from the keyboard and mouse. Other builds show the next step instead. See [the decision](decisions/2026-12-21-update-in-one-click.md).

- A database layout change makes an encrypted backup first, `recall.db-backup-YYYYMMDD-HHMMSS`, kept for 7 days. The menu shows progress; recording starts when it finishes.
- Build with the same Apple Development certificate each time. An ad hoc build changes its signature, so macOS may ask for permissions and the Keychain password again. The installer refuses to replace a certificate-signed app with an ad hoc one unless you pass `--allow-signature-downgrade`.
- A database restore can discard everything since the backup. Quit Recall and all clients first and preserve a copy of the entire data folder. Follow the [upgrade notes](../README.md#upgrade) for the matching version. Never pair a restored database with the newer `recall.db-wal` or `recall.db-shm` files.

## Uninstall

For a downloaded copy, follow [the steps in the README](../README.md#a-downloaded-copy). For a copy built from source:

```sh
scripts/uninstall.sh --dry-run
```

The dry run changes nothing. Without `--dry-run`, the script quits Recall, stops assistant-started `recall mcp` and `recall server`, turns off Start at login, and removes Recall.app and the `recall` link. It then asks whether to delete your history and its Keychain keys; anything but `yes` keeps them. Delete the folder and the keys together.

Left behind: downloaded models, your assistant's MCP entry, and the macOS permission switches. The README's "Uninstall" section says how to remove each.

## Not supported

- Intel Macs, Windows and Linux.
- Updating RC4 from inside the app. [Replace it by hand once](distribution.md#upgrade-an-existing-copy).
- Exporting the whole history in one step.
- Masking secrets in video.
- Telling which browser tab made a sound. macOS reports sound per app.
- Speaker names that last across app restarts.

Sleep, wake, lock and login are covered by tests and simulated runs. The README's "Known limits" lists what has not been through a real cycle.
