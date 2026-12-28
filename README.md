# Recall

**Website and download: [recall-memory.com](https://recall-memory.com)**

Recall is a free, open-source menu bar app for Apple Silicon Macs. Search your screen history and transcripts, then replay the moment you remember. Recording and search run on your Mac. You can choose to keep a full encrypted backup in your own Google Drive, or connect an AI app. An AI app can send the results it retrieves to its provider.

It is a self-hosted alternative to [Screenpipe](https://github.com/screenpipe/screenpipe). We wrote it from scratch in Swift. DECISIONS.md explains why; newer decisions are in `docs/decisions/`.

After installation, use the [first-run guide](docs/first-run.md#2-grant-permissions) to record one harmless moment and find it again. [Features](docs/FEATURES.md) lists what Recall does, what is opt-in and what it does not do.

## Status

Download `Recall.dmg` from the [latest release](https://github.com/Harsha0912/recall/releases/latest) for an Apple Silicon Mac. It is signed with a Developer ID and notarized by Apple. Read the [installation steps](docs/distribution.md#install-from-the-download) first. If you already use RC4 or a copy you built yourself, [move to this version by hand once](docs/distribution.md#upgrade-an-existing-copy). Your history and settings stay.

The download can update itself. Automatic checks are off until you turn them on: choose **Choose How Recall Updates…** in the Recall menu, or open **Settings… > Startup & Updates**. GitHub also provides source archives to [build with Xcode](#build-from-source). No Recall account is required, and Recall has no telemetry.

**Experimental:** Google Drive backup is off until you turn it on. Don't use it as your only copy.

## What Recall records

Recall records four things while it is not paused:

- **Screen text.** Every 2 seconds it reads the window in front through the Accessibility permission: the app, the window title, the text and, in a browser, the page address. It saves a new moment only when something changed. How much of a web page it can read [depends on the browser](#what-recall-saves-from-each-browser).
- **Microphone audio**, whenever Recall is not paused. Turn it off with **Settings… > Calls & Sound > Record Microphone**. Only stretches with speech are saved, each with the second before it.
- **System audio** is off by default. Manual Call Mode can capture sound from several apps. Optional [meeting notes](#meeting-notes) can add sound from one supported app during a detected call. The microphone and system streams are saved separately.
- **Screen pixels.** The visual record keeps an encrypted video of each display. It is on by default. To keep only text, set `"visualRecord": {"enabled": false}` in `config.json`, or turn off **Settings… > Recording > Save Screen Video**.

**Firefox isn't supported yet.** It doesn't share its pages with Recall, so their text and video are left out. A visible Firefox window can also keep system sound out of recordings. This isn't a problem with your settings. Recall can read normal web pages in Safari and Chrome. Safari can also stop system sound during calls; see [Known limits](#known-limits).

How well Recall reads text in common apps, tried with sample text on macOS 26:

- **Works:** Terminal, TextEdit, Notes, Xcode, VS Code, PDFs in Preview, normal web pages in Safari and Chrome, and PDFs from a website in Safari. In VS Code, it can take up to about 20 seconds before your code is first saved.
- **Doesn't work yet:** Firefox, PDF files from your Mac opened in Safari (use Preview), and, in most cases, pages that draw their text as a picture.
- **Not tested yet:** Mail, Slack, Word, Excel, Numbers, Pages, Google Docs, and PDFs in Chrome.

Audio becomes text with speaker labels, on the Mac. Screen text and transcripts are indexed for search by meaning too.

What Recall leaves out. This isn't perfect, and [Known limits](#known-limits) lists the exceptions:

- Password managers, Keychain Access, and a short list of banking and health sites. You can add your own apps and sites (see "Settings").
- Private browser windows whose title says "Private Browsing", "Incognito" or "InPrivate", in the window list or in the title Accessibility reports, and every Tor Browser window. Setting `"recordPrivateWindows": true` in `config.json` turns this rule off; see "Record private windows". Windows of Tor Browser stay out of text and video either way.
- A browser page whose address Recall cannot read, because it cannot check that page against the blocked sites.
- Password fields, in the saved text. The video shows them as your screen does, so a password you reveal is visible there.
- The mouse pointer, unless **Steady Video Sampling** is on.
- Recall's own menus, dialogs and approvals. Recall's other windows are left out too, unless you turn on [Record Recall's Own Windows](#recording-recalls-own-windows).

Before saving text, Recall masks card numbers, PINs, security codes, API keys, private keys and passwords as `[REDACTED:card]` and so on. Transcripts go through the same masking. Every MCP answer goes through the masking again on its way out, so the newest rules also apply to text saved before they existed. They don't recognize every secret. Video cannot be masked: a secret visible in an app that is not excluded ends up in the video. "Known limits" has the details.

If you connect Claude Code, Claude Desktop or Codex, the assistant can send Recall's answers to its model provider. Recall downloads the speech and meaning search models from Hugging Face the first time they are needed, with no account. Signed releases can also check for updates, if you allow it.

### What Recall saves from each browser

Checked on December 22, 2026, with ordinary generated pages with accessible text in a normal window. Firefox was tried several times, the others at least once, for about 30 seconds.

| Browser | Page text | Title and address |
|---|---|---|
| Safari on macOS 26.6 | yes | yes |
| Chrome | yes | yes |
| Edge 159 | no | yes |
| Brave | no | yes |
| Vivaldi 8.3 | no | no |
| Opera 142 | no | no |
| Firefox | no | no |

Edge and Brave show their page to other apps only after a request that Recall sends only to Chrome. The table covers screen text, not video or sound. Other kinds of pages and other browsers were not part of this check.

## Install

You need an Apple Silicon Mac. Recall runs on macOS 14 or newer, and meaning search needs macOS 15 or newer. On macOS 14, search is keyword only.

Open the [downloaded disk image](docs/distribution.md#install-from-the-download) and drag Recall into Applications. If Finder asks to replace an existing copy, read [how to move from an older copy](docs/distribution.md#upgrade-an-existing-copy) first.

### The `recall` command in a downloaded copy

Many parts of this README use the `recall` command. It is inside Recall.app, but the download does not add it to Terminal. To use it, paste this line into Terminal first:

```sh
alias recall=/Applications/Recall.app/Contents/MacOS/recall
```

It works until you close that window. To keep it, add the same line to `~/.zshrc`. If you built Recall yourself without a certificate or use RC4, macOS can ask for your login password the first time, because it sees the command and the app as two programs. The same can happen when an AI app first uses Recall. If Recall is in the Applications folder in your home folder, start the path with `~/Applications` instead. The app itself doesn't need any of this.

### Build from source

Building needs Xcode 26 or newer, because the package needs Swift 6.2 (`swift-tools-version: 6.2` in `Package.swift`). Xcode 26 itself needs macOS 15.6 or newer, so you build on a newer macOS than the oldest one Recall runs on.

```sh
git clone https://github.com/Harsha0912/recall.git recall-source &&
cd recall-source &&
scripts/install.sh
```

The script builds Recall.app, copies it to `~/Applications` and links the `recall` command into `~/.local/bin`. It never uses sudo. If `~/.local/bin` is not on your PATH, it prints the line to add to `~/.zshrc`. At the end it prints the permission steps.

- `--prefix /Applications` installs for every user of the Mac, if you can write there.
- `--app path/to/Recall.app` installs a build you already have instead of building.
- `--bin-dir DIR` puts the `recall` link somewhere else.
- `--update` checks an existing install, asks that copy of Recall to save and quit, and reopens it if it was running.
- `--force` also requests a normal quit. It can replace an existing command file. Prefer `--update` for upgrades.
- `--allow-signature-downgrade` lets an ad hoc or unsigned build replace a certificate-signed copy. Use this only if you accept possible permission and Keychain prompts.

Then run `open ~/Applications/Recall.app`. An icon appears in the menu bar, and on the first launch a welcome window walks through the three permissions.

### Upgrade

Source builds do not check for updates in the background. Choose the next version you want to build. Use the same signing identity, install folder and command folder as before. If you signed with a certificate, stick with your original source format. Switching between Git and an archive can leave the installer unable to compare database versions.

- **Source ZIP.** Extract the new archive into a fresh folder and open Terminal there.
- **Git.** For the development branch, switch to `main` in a clean checkout and run `git pull --ff-only`. For a particular release, check out the revision named on the release page instead.

From that folder run the following command, adding the same `--prefix` and `--bin-dir` if you used them the first time.

```sh
scripts/install.sh --update
```

The installer builds and checks the replacement first. If the installed app is running, the installer asks that copy to save and quit. If it cannot confirm the app has stopped, it leaves the installed files in place. A slow quit can finish later. Open Recall yourself if it closes after the installer has stopped.

**With matching database versions recorded in both builds**, text connections can stay open while you update. An existing connection can keep using the old version. Reconnect the Recall server in your chat app to pick up new tools and instructions. Screen image sessions end with the app. Reconnect to request images.

**For a source ZIP**, close the Recall connections in your chat apps first. The apps can stay open. ZIP builds lack the Git revision and database layout stamps. If either build lacks those stamps, a running helper can block replacement. You can also choose **Quit & Close AI Connections** in Recall. If a client reconnects while the update builds, turn off that connection until the update finishes. Wait for running commands to finish and retry the update. If you quit manually, open Recall again yourself. A client using an older helper may need to turn its connection off and back on.

A change to the database layout needs extra care. Follow the instructions for that release and close every older reader before opening the new library. Signed installs with different layout stamps require a separately reviewed upgrade. If the menu says **Database Unavailable** because another process still has the database open, close the old reader. Recall tries again within about 30 seconds, or choose **Retry**.

Before it changes the layout, Recall checkpoints `recall.db` and copies it, with `-wal` and `-shm` if they are there, to `recall.db-backup-YYYYMMDD-HHMMSS` in the same folder. The copy is still encrypted with the same key. If the copy fails, for example because the disk is full, Recall changes nothing and stops with a message saying how much space it needs. The retention run deletes each backup once it is 7 days old, or up to 30 days after `recall.db` went missing, and `recall status` shows the backups until then. Restoring an older backup discards everything recorded since that backup. Before restoring, stop Recall and every command using the data folder and keep a separate copy of the current data. Put the older build back without launching it. Remove `recall.db-wal` and `recall.db-shm` if present before restoring the backup as `recall.db`.

While the upgrade runs, the menu shows a percentage. Recording starts when it finishes. `recall status` shows upgrade progress, and other `recall` commands wait for the upgrade and say so. On this Mac the upgrade to shared text blocks took 30 seconds for 100,000 made-up moments of about 3,000 characters each (a 1.2 GB database, so a 1.2 GB backup), measured with a debug build (release builds not timed yet).

### Why the signing step matters

macOS uses Recall's code signature when deciding whether to allow access to the Keychain and other protected resources. Reusing the same Apple Development identity helps macOS recognise the app across upgrades. You may still need to grant permissions again.

If the build script cannot find an Apple Development certificate, it signs ad hoc. The installer warns before installing an ad hoc or unsigned build. If the installed app has a certificate signature, the installer stops before quitting or replacing it, even with `--force`. Rebuild with the same identity or explicitly accept the risk with `--allow-signature-downgrade`.

To get a free certificate, open Xcode, go to Settings, Accounts, sign in with your Apple ID, then Manage Certificates, +, Apple Development. To pick a different certificate, set `RECALL_SIGN_IDENTITY` to its SHA-1 before building.

### Build without installing

`scripts/build-app.sh` builds and signs `build/Recall.app` with the `recall` command inside it, and installs nothing. `scripts/install.sh` runs it for you. CONTRIBUTING.md shows how to build and test while you work on the code.

Use the `recall` inside Recall.app, not `swift run recall`. The `swift run` copy is not signed like the app, so the Keychain asks for your password before it can open the database.

### Google Drive sign-in (optional)

The signed download can already sign in to Google Drive, so you can go straight to [Back up everything](#back-up-everything-and-restore-it-on-a-new-mac-optional). The next steps are only for a copy you build yourself.

A build needs a Google OAuth client for this, and its ID and secret are not in this repository. Without one, the build works as before and cannot sign in to Drive. To add yours, create a Google Cloud project with the Drive API on, a consent screen with only the `https://www.googleapis.com/auth/drive.appdata` scope, and an OAuth client of type "Desktop app". Then put the two values in `google-oauth.env` at the top of the repository (git ignores it) and run `scripts/build-app.sh`:

```sh
RECALL_GOOGLE_CLIENT_ID=1234-abc.apps.googleusercontent.com
RECALL_GOOGLE_CLIENT_SECRET=GOCSPX-...
```

The script reads the two variables from the environment first, and reads `google-oauth.env` only when they are not set. A shipping build leaves the client out unless `scripts/release-values.sh` says Google Drive is on. Forks should use their own client. While the consent screen is in "Testing", only its test users can sign in, and Google makes them sign in again every 7 days.

In the signed download, and in a build with a client, Settings offers [Back Up Everything](#back-up-everything-and-restore-it-on-a-new-mac-optional).

The older setting **Keep old video and audio on Google Drive** has ended, and nobody can turn it on any more. If an earlier build left it on, Recall sends nothing there and deletes no recordings, text or database copies by age or space until you turn it off in **Settings… > Storage**. The menu then says **Storage Limits Are Off…** when nothing else needs your attention. Until you turn it off, text can stay longer than your limit and the disk can fill up. In a build with a client, recordings that are only on Google Drive still play while you're signed in, and a copy goes when you delete its recording. When you turn it off, your limits apply again, also to recordings that never reached Google Drive, and Recall can't play the ones that are only there any more. To keep more, raise the limits in `config.json` first; Recall reads them again when you turn it off. Recall asks whether to keep the copies on Google Drive or delete them. Deleting removes all video and audio that Recall archived in that Google account, also from another Mac, but leaves full backups. If it finds no copy of a recording that this history knows, as in another account, it deletes nothing more and asks again. A build without a client can't reach them. If the copies stay, they also stay when you delete a recording here or a limit does, and Recall says so in Delete Recent, `recall delete`, `recall status` and Settings. To delete them yourself, open Google Drive in a browser with the Google account you used and choose **Settings**, then **Manage apps**. Find Recall there and choose **Options**, then **Delete hidden app data**. That deletes all of Recall's video and audio in that account, also from another Mac, and full backups. In a build you made yourself, the entry has the name of your Google project. **Disconnect from Drive** in the same menu may leave the copies there.

### Back up everything and restore it on a new Mac (optional)

This is experimental. Keep your old Mac until you've checked the new one.

It is off until you set it up, and nothing is sent before that. It needs the signed download, or a build with your own Google client, as above.

1. In **Settings… > Storage**, choose **Connect Google Drive**. Google's page opens in your browser. Allow access there.
2. Save the recovery code that Recall shows, then type its last 4 characters. The first backup starts by itself. If you stop before that, nothing is sent and Recall signs out of Google again. If it quits there, it signs out the next time it opens your history. The sign-in stays if something else needs it, such as an older backup that your recordings play from, or if Recall can't tell or can't remove it.

Recall then sends an encrypted copy of your screen text, transcripts, database and some settings, and all finished video and audio, to a hidden Recall folder in your Google Drive. Google can't read what's in the files, but it does see their number, sizes and dates, which are video or audio, and when something is deleted. The settings are the ones in `config.json`, such as storage limits, shortcuts and excluded apps. Others, such as recording Recall's own windows and remote access, stay on this Mac. Search indexes are part of the database, so they go too. Browser video that Recall saved without an address stays on this Mac.

It only copies. This backup removes nothing from this Mac, and Recall's storage limits work as they do without it. Only a restored Mac differs, see below. What is deleted here, by you or by a limit, is deleted from this backup too. Copies that the older Google Drive setting made, and earlier backups, stay as described below.

If you use Recall on another Mac with this Google account, update it there first, but not on an old Mac you've restored from: leave Recall quit there, see below. An older version can delete this backup when someone turns off its Google Drive setting and deletes the copies.

Before you go back to an older version of Recall on this Mac, turn this backup off and wait until the **Connect Google Drive** button is back in **Settings… > Storage**. An older version doesn't tell the backup what you or a storage limit delete, so restoring can bring it back. While it's off there is no backup, and turning it on again gives you a new recovery code. Recordings that are only on Google Drive, as on a restored Mac, can't be played once it's off, so don't go back if you still need them. If you left the backup on, choose **Back Up Now** after you update again. Once Settings shows a last complete backup from after that, a restore of this backup no longer brings those back. An older backup that is still on Google Drive can.

Text and the database go together about once a day while the app runs, and again after you delete something or change a setting. If a backup keeps failing, Recall waits longer between tries, up to a day. Video and audio go separately in the background, and a long history can take hours. Settings shows how many recordings aren't on Google Drive yet. If the backup has stopped, the first line there says why. The time of the last complete backup is not when it finished. It says up to when the backup goes: what Recall had saved by then. Before you erase your old Mac, look in Settings whether sound clips still wait for their words. A restore won't add those words, and pausing deletes the clips from the last minute, so wait for them first. Then pause recording and choose **Back Up Now**. Wait until the time of the last complete backup in Settings is after you paused. That can take 20 minutes or more. Browser video that Recall saved without an address isn't in the backup and will be lost. The same goes for recordings from an earlier history on this Mac, from before its database went missing. Settings says how many there are. A backup only counts as complete once your text, the database and all video and audio up to that time are on Google Drive.

- **Recovery code.** Recall shows it once and asks for its last 4 characters before anything is sent, so check that you saved all of it. It keeps no copy. Don't save the code in Notes or a document on this Mac, because Recall may record it there. Without a code, nobody can open the backup, including you. Anyone with the code and your Google account can. An earlier recovery code keeps working until the older backup is removed from Google Drive.
- **Safety copy.** Before the first backup, Recall keeps a copy of your database on this Mac for 7 days, or longer while the older Google Drive setting is still on. If it can't make one, the backup doesn't start. A restored history gets no such copy, and **Delete Recent** removes it earlier.
- **Deleting.** What you delete here is also removed from what a restore brings back. Recall usually sends each delete within a couple of minutes while it can reach Google Drive. If it can't, for example offline or signed out of Google, and you lose the Mac before it can again, restoring can bring back what you deleted.
- **Space.** The last backup stays until the new one is checked, so Drive needs room for two. Recall warns you when Drive is almost full or when no backup has finished for 3 days. It also warns when video and audio are more than 3 days behind.
- **Turning it off** removes this Mac's backup from Google Drive, with its video and audio. Everything stored on this Mac stays, but recordings that are only on Google Drive can't be played after that. Recall counts those and asks first. If Recall can't remove the backup and you choose to leave the copy there, it stops removing, also when it can only finish turning off later. What it has already removed, or is just removing, stays gone. If it can't save your choice, for example because the disk is full, it says so, and the choice holds only until Recall quits. If you restored this history onto another Mac that hasn't finished copying its recordings, that Mac loses them too. Backups of other Macs stay.
- **Clipboard.** If you copy the code, Recall clears it after 90 seconds or when it quits, unless you copied something else since.

**To restore on a new Mac,** first let the old one finish, if you still have it: follow the steps above for erasing it, but don't erase it. Then turn off **Open at Login** in its Recall settings and quit Recall there. On the new Mac, open Recall and choose **Restore from Google Drive…** in the setup window before you start recording, skip or close that window. After that, Recall has a new history and can't restore. To find your code first, leave the window open or quit Recall from its menu. The offer is still there when you reopen it. Use the same Google account and type your recovery code. Recall then says how many recordings won't play, because the backup has no usable copy of them. A storage limit may have removed them, or they may still be in the older Google Drive archive. The others play from Google Drive. Up to 5 minutes of video before the backup can be missing, and what the old Mac recorded after it isn't there. Sound clips that had no words yet don't get them any more. Only deletes that reached Google Drive are applied. If the backup has settings, they replace the ones on this Mac, so check **Never Recorded** and **Hidden from AI** in Settings before you record. What you excluded on the new Mac earlier, or on the old Mac after that backup, may not be there. Your time limits apply on the new Mac too, also to recordings that are only on Google Drive. The space limit leaves out video and audio from before the restore. So what you play from then stays on this Mac until your time limit or you delete it, and Recall can use more space than the limit. If your history is more than a week older than the date (3 days with a limit under 14 days), Recall asks before it deletes anything by them. Browser video that Recall saved without an address was never uploaded, so it isn't included. The new Mac isn't backed up until you choose **Back Up This Mac**. Choose it right away. The new Mac's older recordings are only in the old Mac's backup until this Mac has copied them. They then take up room on Google Drive twice, until you remove the older backup. If you turn the backup on later in Settings instead, you get a new code to save.

Keep the old Mac and its backup until **Settings… > Storage** says this Mac has its own complete backup. Until then, some recordings may be only in the old Mac's backup. So keep Recall quit on the old Mac, with **Open at Login** off. If that Mac is off, leave it off. If you've already quit Recall, you can also turn that off in System Settings > General, under Login Items, without opening Recall. If it opens anyway, quit it. If you restored while it was still sending recordings, let it finish first. If sending has stopped there and you can't fix it, don't wait. Recall doesn't record while it's quit. If it runs there, it deletes recordings by its own time and storage limits, also from that backup, and then they don't play on the new Mac any more. If some recordings on the old Mac still don't play on the new one after that, leave Recall quit on the old one, because its limits can delete them. Once the new Mac has its own complete backup, **Remove the Older Backup…** appears in its **Settings… > Storage**. If that backup may hold something this Mac doesn't have, Recall asks again first. If you don't back up the new Mac, older recordings that aren't on it play only while they're in the old Mac's backup. While the backup is off on the new Mac, Recall removes nothing from the old one, and each delete that it can still hold says so. If the Google account also has copies from the older Google Drive setting, that setting doesn't come back on the new Mac, and Recall can't delete those copies from there.

If Recall ever has to start a new history on this Mac, the backup of the lost one stays on Google Drive, and Settings says so. It can still hold what you delete later. Recall never removes it by itself. If you turn the backup off and leave its copy there, Settings and later deletes say that it may still hold what you deleted, and Settings says how to delete it yourself. If the part of the database that keeps track of the backup is damaged, backups stop, and Settings says how to delete the copy in Google Drive yourself, also after you turn the backup off.

## Grant permissions

| Permission | What Recall does with it | Without it |
| --- | --- | --- |
| Accessibility | Reads the text on your screen so you can search it | No Accessibility text. Recall may also exclude browser windows from video and silence system audio when it cannot check them. |
| Screen & System Audio Recording | Keeps the visual record. Records the other side of calls only if you turn on Call Mode or meeting notes | No visual record, no call audio |
| Microphone | Saves speech the microphone hears, yours and other people's | No microphone audio |
| Calendar (optional) | Suggests a title and invited names for a finished meeting only when you choose **Fill From Calendar…** | Enter a title and names yourself |

**On macOS 27.3 or later,** macOS asks how much Recall may read when you allow Accessibility. Click the gray **Override System Protections**, not the blue **Choose Apps**, so Recall can read every app. Recall shows the steps. [More about it](docs/first-run.md#2-grant-permissions).

Choose the permissions you want in the welcome window. A green check means macOS granted that permission. You can skip the optional Claude Code connection and search locally. **Connect** adds a user-level `recall` entry in Claude Code. If you already have a different one, Recall leaves it alone unless you choose **Replace Entry**. You can [check your current setup](docs/first-run.md#instructions-for-your-agent) first. If setup fails, Recall shows the command without changing your clipboard. For a new entry only, select the command, Control-click it and choose **Copy** to use it in Terminal.

On first launch, check that Recall is paused. Choose **Start recording** when ready. At **Recording requested**, check the Recall menu for active sources. **Access needed** names what Recall can’t use yet, and **Review Permissions…** opens the right page. **Recall can’t record yet** means it has none of them. Choose **Open search** for local history or **Check your first answer** for a guided search and an optional comparison with your agent. The guide opens without connecting an app.

**Skip for now** and closing the welcome window leave the recording state unchanged. If paused, choose **Resume Recording** in the menu when ready. Until Recall has saved something, the menu says **Setup Not Finished** while it is paused with no end time. It doesn’t when it finds an older history or can’t tell whether there is one. **Finish Setup…** opens the window again. Opening Recall while it runs does too, but only once each time Recall runs, and not after **Finish Setup…** has already opened it. The window comes back if a permission you had not skipped goes missing. To ask again, choose **Settings → Permissions → Request Missing Permissions…**. On source installs, `recall permissions` lists the steps.

If macOS asks you to **Quit & Reopen** after allowing screen recording, do so and recheck the Recall menu. macOS 15 and later can also ask whether Recall may "bypass the system private window picker". That is its question about recording the screen without choosing a window each time. Choose **Allow** to keep screen video and call sound. macOS can ask again later. On macOS 27.2 or earlier, if Recall is not in the Accessibility list, click +, pick Recall.app and turn it on.

### Start at login

On a new install, "Start Recall when I log in" is already on in the welcome window, and you can turn it off there. If Recall was already on this Mac, your setting stays as it was. To check or change it later, use **Settings… > Startup & Updates > Open at Login**, or run:

```sh
recall login-item status
recall login-item enable
recall login-item disable
```

This uses Apple's `SMAppService`, so Recall shows up in System Settings, General, Login Items. Sometimes macOS wants you to approve it there first. Then `status` says `requires-approval`. When you turn it on yourself, Recall opens that page for you. On a new install, the welcome window tells you instead. Use the `recall` that install.sh linked. A copy outside Recall.app, such as `swift run recall`, cannot change the login item and says `not-found`.

## The menu bar

The menu bar icon is an arch, open at the bottom, like the one in Recall’s logo. The mark inside shows what Recall is doing:

| Inside the arch | Meaning |
| --- | --- |
| A dot | Recording |
| Two bars | Paused by you |
| A padlock | Paused because the screen is locked |
| `!` | Needs the Accessibility permission, or is recording without screen video or the microphone because your saved choice was lost |
| An X | Stopped with an error |
| Three small dots | Starting |

A small phone next to the icon means manual Call Mode is on. **Notes** means a meeting range is active. **Marking** means you started a context range. Hover over the icon to read the state in words.

When the menu bar is full, macOS moves icons it has no room for behind « at the left of the status icons, and draws nothing for them. A full-screen app hides the whole bar. Recall notices when its icon is not showing: `recall status` then has a "Menu bar" line saying where to look, and the welcome window says the same. You can use these commands even when the icon is hidden.

```sh
recall pause                   # and recall resume
recall call-mode on            # or off
recall server on               # or off: Settings > Developer > Local Server
recall login-item enable       # or disable: Open at Login
recall quit                    # Quit Recall and close its AI connections
```

`recall quit` does what **Quit & Close AI Connections** does: it asks the running app to quit, waits up to 20 seconds for it to finish saving, and prints how many AI connections closed. `recall quit --app-only` quits only the app, like **Quit Recall**.

The menu shows recording status, whether private windows are included and an action when something needs attention.

- **Search Recall…** opens native search. Press Option-F from any app, or choose another shortcut in **Settings… > Shortcuts**. Search works with the local server off. Press Command-C to copy the selected result's text or Command-R to show it in its Timeline. If you selected some text yourself, Command-C copies that instead.
- **Replay Last 30 Seconds** opens the search panel on the last 30 seconds. "Replay" below says what it shows and when.
- **Pin This Window** notes the app, title, address and time of the window in front. `recall pins` lists your pins, and connected AI apps can see recent ones. A pin doesn't keep the text, sound or video from that time any longer. The pin itself is deleted with the text from that time: after 90 days by default, when you delete that time, or when Recall removes old text to save space, which is off by default.
- **Pause Recording** stops capture until you choose **Resume Recording**. **Pause For** offers 15 minutes or 1 hour.
- **Delete Recent** asks for confirmation before deleting the last 5 minutes, 15 minutes, 1 hour or 24 hours.
- **Settings…** opens in Quick Search. You can also click the gear in Search or press Command-comma. Click **Search**, press Escape or use your search shortcut to return. Click the pin at the top to keep either view open while you work in another app. Drag an edge to resize the window. Command-W closes it and clears the pin.
- **Quit & Close AI Connections** stops Recall and asks every registered `recall mcp` and `recall mcp-visual` helper for this data folder to close. Helpers get a short time to finish a reply. A blocked reply can be interrupted. New connections pause for up to 30 seconds, or until you reopen Recall. Older helpers and a separate `recall server run` are outside this action. To use Recall in that AI app again, reconnect its Recall server or start a new session.
- **Quit Recall** stops Recall. Open text connections can keep answering from your history. Screen image sessions end when the app closes, including during an update. Reconnect to request more images.

Type in **Search Settings** or press Command-F to find a setting. Everyday words work, such as “incognito” or “Grok”. Return opens the setting.

| Settings section | What you can do |
| --- | --- |
| Recording | Toggle **Save Screen Video**, the video trials and recording of Recall’s own windows. Turning off video stops video and its OCR fallback. Audio settings stay the same. |
| Calls & Sound | Turn the microphone on or off. Choose meeting notes per app. Toggle **System Audio (Call Mode)**. Review unverified browser audio here. |
| Never Recorded | See, add and remove the apps and websites Recall leaves out from now on. What's already saved stays. |
| AI Apps on This Mac | Manage Codex and Claude Desktop, copy context for Claude or get the Claude Code connection command. |
| Cloud AI Apps | Set up, check or stop a personal remote MCP client. |
| Hidden from AI | Hide an app from AI with **Add App…**, change how long it stays hidden, or stop hiding it. |
| Shortcuts | Set the Quick Search shortcut, review other shortcuts and use the context time marker. |
| Storage | Check local database and media sizes, refresh available disk space, open the data folder, and manage Google Drive and the full backup when available. |
| Startup & Updates | Change **Open at Login**, check the version and choose how Recall updates. |
| Permissions | Check macOS access or request missing permissions. |
| Status | See today's activity, recorder details and errors. |
| Developer | Enable the optional local server for your own scripts. |

When the screen locks, the screensaver starts, or another user switches in, Recall stops screen text, audio and video, and starts again when you come back. It saves the open audio chunk and the 5-minute video file in progress first, the way quitting does, so most of it is kept. What is lost: the last 2 to 5 seconds of video, the last few seconds of the Mac's sound in Call Mode, and up to about 30 seconds of the call app's sound in a detected call. A pause you chose yourself stays on. When the Mac sleeps, Recall stops every recorder and starts them fresh on wake.

## Pause

Click the menu bar icon and pick **Pause Recording**, press Control-Option-Command-R in any app, or run `recall pause`. The shortcut pauses for 1 hour, like **Pause For > 1 Hour**, so one press cannot stop recording all night; the menu item and `recall pause` pause until you resume. Screen text, audio and the visual record all stop within about a second. The menu says **Pausing…** while Recall waits for the recorders to close. Pausing throws away the audio chunk and the 5-minute video file still in memory, and every saved audio chunk from the last minute that is still waiting for its words, clip and row included, because the moments just before a pause may be private. **Resume Recording**, the same shortcut or `recall resume` starts them again.

Pause does not go back further than that. Older speech that is still waiting, for example while the speech model downloads, stays and gets its words later. A clip that began more than a minute before the pause keeps only the part from before that minute, or goes completely if Recall cannot cut it. A clip that is already being transcribed when you pause finishes and stays, and audio and frames saved before the pause stay. Opening Replay starts saving recent speech and frames sooner (see "Replay"), so more of the moments just before a pause may already be saved when you pause. Pause does not delete them. To remove them, use **Delete Recent** or `recall delete`.

The timed pauses under **Pause For** and the shortcut's 1-hour pause start recording again on their own when the time is up. The end time is saved in `control.json`, so if Recall quits during a timed pause, it starts paused and resumes on time. Any pause or resume you make, from the menu, a shortcut, `recall pause`, `recall resume` or `POST /v1/control`, cancels the timer, so an old timer never resumes over a pause you chose.

Quitting Recall from its menu stops everything too, once it has quit. From 1.0.10 on, if **Delete Recent** is still running, Recall waits for it before it quits, and goes on recording until then. If the delete fails or takes too long, Recall can stay open. Then it tells you, and goes on recording until you quit again. If you don't want that, choose **Pause Recording** before you quit.

```sh
recall pause                 # stop all recording
recall resume                # start again
recall call-mode on          # also record system audio, the other side of a call
recall call-mode off         # end manual mode, keeping per-app preferences
```

Two global shortcuts work by default. Option-F opens Quick Search. Control-Option-Command-R pauses for an hour or resumes. To change Search, open **Settings… > Shortcuts**, click the current Quick Search shortcut and press a combination such as Control-Option-Command-F. Esc cancels. Clear turns the shortcut off. Reset returns to the configured shortcut. A conflict keeps the previous working shortcut.

Call Mode, Copy Context, Pin This Window and Replay have no global shortcut unless you set one. Existing explicit choices still apply. Shortcuts inside Search stay the same.

## Meeting notes

On macOS 14.2 or later, open **Settings… > Calls & Sound > Meeting notes**. Each app starts at **Off**. Choose **Ask me** to see a small offer when an app may be joining a call. **Skip** dismisses the offer for that meeting. An offer that runs out before Recall confirms the call, or is lost to a brief unclear signal, comes back once the call is confirmed. It needs a new yes. The same choice is available from the menu bar while the offer is open.

- **Microsoft Teams and Webex** can add system audio from the selected app after Recall detects a call. In the offer, choose **Take Notes** for one call. For future calls without a prompt, choose **Always during detected calls** for that app in **Settings… > Calls & Sound > Meeting notes**. This can include other windows, alerts and people in that app. Get consent first.
- **Zoom** asks every time. When you accept, Recall marks a range of your microphone transcript. Once it detects a call, it also adds Zoom's sound, so the other people are included. This can include Zoom's other windows and alerts. If the call can't be confirmed, or Zoom is excluded or hidden from AI apps, the notes use only your microphone and the review says so. If Zoom's sound stops partway, the notes carry on with your microphone and the review says other people may be missing.
- **Google Meet** works in Chrome and Safari, and needs the Accessibility permission. Recall asks on every call. If your settings leave out private windows, which is the default, the notes **use only your microphone** from the start. Recall can't always tell if a hidden browser window is private, so it leaves out the browser's sound. The offer, the menu and the review say that only the microphone is used. Then there is no offer while the microphone is off. If your settings include private windows and you accept, Recall records **sound from every tab in that browser**, private windows too and not only Meet, until the call ends, because macOS can't separate one tab from the rest. That sound can go on after the Meet call, for example while another call runs in that browser. Stop the notes to be sure. While it records, the menu says **Recording all browser sound**, and **Stop Meeting Notes** ends it. When Recall sees a blocked site in front, or a browser window on screen that it can't read and your settings leave out, the browser's sound stops for that call, as with other system sound, and the notes carry on with your microphone. A blocked site in a background tab can be heard. If you exclude the browser or `meet.google.com`, or hide them from AI apps, Recall reads no page for this and makes no offer. If you hide them during a call, any browser sound stops and the notes carry on with your microphone, or end if it's off. If the browser's sound was missing or stopped, the review says other people may be missing. To recognize a call, Recall checks the address of the page showing in each browser window, its tab titles and the page's **Leave call** button, only while the browser uses the microphone. It never saves the address or titles for this. If your settings leave out private windows, it skips the ones it recognizes before reading them. Your answer counts for one room. If Recall sees a different Meet room, the notes end and it asks again. It tries to wait until you join, but this has not been tried with a real Meet call, and an offer could appear in the lobby. Accepting it starts recording at once. In Safari it recognizes a call only when Meet is in English. Keep the call's tab in front until the offer appears. Other browsers, other browser meetings and other apps have no automatic option.

Detection uses local audio activity and call signals. It can miss meetings or mistake a device check for one. It waits for an active recording and a confirmed unlocked session. On some Macs this may require a normal lock and unlock while Recall is running. If the signal becomes uncertain, a permission expires, or the session is interrupted, automatic meeting audio stops. This may leave gaps. It can happen in the middle of a call that goes on: the notes then end, and the menu no longer shows **Stop Meeting Notes**. With **Ask me**, Recall offers notes again when it next confirms a call. It doesn't if you skipped or ignored the offer, stopped the notes, paused, locked, deleted history or used Call Mode, or if the sound was refused or had already stopped. Google Meet notes that use only your microphone from the start are usually offered again after a gap. With **Always during detected calls**, it stays off until the app stops using audio, unless you chose that setting during the call. When a call ends, Recall saves what was said up to the last time it confirmed the call. Pausing, locking or choosing **Stop Meeting Notes** discards the unsaved end instead. If Recall knows that sound from the call was lost, or the microphone stopped for a second or more, the review says its coverage is incomplete. Manual Call Mode has its own broader scope and pauses automatic detection.

Choose **Stop Meeting Notes** to end just this range. Afterward, open **Review Last Meeting…** for one page of notes. Recall puts quotes it picked from the call under **To-dos**, **Decisions** and **Questions**. Click any line to edit it, tick a to-do, press Return for a new line, or type under **Notes**. Click a time to see that quote in the transcript, which is folded at the bottom. Times on the page are local. Copied times are in UTC. Choose **Refresh Transcript** in the **…** menu for late speech. Check the quotes before relying on them. The draft can contain unrelated conversation from that time. Choosing **Fill From Calendar…** in the same menu may ask macOS for full Calendar access. Recall checks for one matching invitation. Invited names are labels, never proof of attendance or who spoke.

**Copy Notes** copies your edited draft. **Copy Meeting Context** copies a time range, any supplied names or tags and a request for a summary. Paste it into a connected chat only if you want the agent to retrieve that context. Its model provider may receive the results. Recall sends nothing automatically. Recall asks before you close the window or quit from its menu with edits you have not copied. Anything else that would quit Recall, such as `recall quit`, an update, logging out or shutting down, is refused until you copy or discard them. `scripts/uninstall.sh` is an exception: it stops Recall after 15 seconds, and edits you have not copied are lost. Force Quit and a crash lose them too. When the Mac locks or sleeps, the screensaver starts, the screen turns off or another user takes over, the page closes at once. Edits you have not copied stay in memory, and Recall never writes them to disk. The page comes back once the Mac is confirmed unlocked. Quotes that Recall can no longer show are left out, with any rewording of them. Calendar suggestions you did not change are left out too. Deleting history while you are away drops these edits, and so does quitting Recall before it has confirmed the unlock. The latest range lasts for the current launch and is replaced by the next completed range. Existing recording retention still applies.

## Delete recent history

The menu's **Delete Recent** submenu (the last 5, 15 or 60 minutes, or the last day) asks first, then says what it removed. After you confirm, wait for **Deletion result** before you quit Recall, log out, restart or shut down. Otherwise the delete may not finish. While a big delete runs, Recall can't save new screen text, so the words of a page you open and leave in that time may be missing from search. In a very large history, deleting the last day can take several minutes. Recall also deletes any copies of your history it made on this Mac before an upgrade, no matter how old they are. From a terminal:

```sh
recall delete --last 15m         # says what it would do, deletes nothing and exits with an error
recall delete --last 15m --yes   # deletes screen text, transcripts, audio, video and vectors
recall delete --last 1d --yes    # deletes the last 24 hours
```

`--last` takes any whole number of minutes (`m`), hours (`h`) or days (`d`), up to a week. A recording that only partly falls in the range is deleted whole. If `recall.db` is missing or empty, the command deletes nothing and says so.

**A page that was already open when the range began.** Recall saves a page's text when it first appears or changes, so its text can be older than the range. **Delete Recent** in the menu removes that page too:

- Its saved text, title, address and pins go, however long ago you opened it. If Recall was paused, locked or asleep when the range began, or had a window in front that it does not record, the page goes only if it was on screen again during the range.
- Very similar copies saved just before it go too, but only of the same page: the same app, title and address, last on screen up to an hour before the newer version was saved. "Diary" and "Diary (Edited)" count as the same title.
- A page over 20,000 characters is saved in parts. The part just before the open one goes too, if Recall knows that both belong to the same page. A very long window, such as a long chat or Terminal session, can have many small parts. Of those, every part that still had at least half of its lines in the window goes, if it was saved since Recall last started.
- **Pictures from before the range stay in Timeline and still show the page.** Timeline lists them with the app's name and the times only. Recall never gives these pictures or that entry to AI apps, whether or not you hide anything. `recall frame` cannot get them either. An older version of Recall does not know this rule.
- If you record [Recall's own windows](#recording-recalls-own-windows), every such recording made since the oldest of these texts was saved goes too, with its video.
- If the page is still open and Recall is recording, its text is saved again as new.

Some text can stay:

- Recall knows which page was open only since it last started. If the range began before that, or if it could not read the screen at that moment, it keeps the page and says so. A longer range removes it.
- `recall delete` runs outside the app and does not know which page was open. It keeps that page and says so, unless the page changed during the range. While Recall is running, use **Delete Recent** in the menu instead.
- An older copy stays if its title or address was different, or if more than about a tenth of it is not in the open page. An earlier visit stays too, if you opened another page in between.
- Recall reads only the window in front. Text from another window that was in view stays if it was read before the range.

Deleting the same range again removes nothing more, unless you opened something again in between.

Recall.app holds some recordings in memory before it saves them: the audio chunk in progress, chunks waiting for transcription, and the 5-minute video file in progress. A delete drops those first, then deletes what is saved, so the deleted minutes cannot be saved a moment later.

- The menu does both steps inside the app.
- `recall delete` runs in another process. If Recall.app is running with the same data folder, the command asks it through `control.json` to drop what it holds, and waits up to 3 seconds for the answer in `app-status.json`. If a source is still stopping after its timeout, the app asks it to discard its buffers but withholds confirmation. Only a confirmed request prints "Recall.app dropped the audio and video it held in memory."
- If Recall.app is not running, nothing is in memory and the command deletes straight away.
- If the app runs but does not answer within 3 seconds, the command still deletes what is saved, and prints a warning that the app did not confirm. Audio or video the app saves from memory after that point can survive the delete. Run `recall pause`, run the same `recall delete` again, then `recall resume`.

While the older Google Drive setting is on, deleting audio or video queues removal of matching Drive copies. The result says when removal is pending. Retries need that setting on and a Google sign-in. If you turned the setting off and kept the copies, the result says that they may still be on Google Drive and how to delete them. Recall cannot remove copies you have shared elsewhere. The command reports failure if a media file or upgrade backup could not be removed, or if the Drive request could not be queued.

When Back Up Everything is on, a delete is also sent to the backup, so a restore doesn't bring it back. That usually happens within a couple of minutes while the app can reach Google Drive. An earlier backup, such as the one a restored history came from, can keep what you delete. The result says so.

A chunk that is being transcribed at that moment still finishes. If its audio was deleted, its transcript is not saved.

Once a delete finishes, the deleted items no longer show up in new searches, a newly opened Timeline or answers to AI apps, and Recall can't open them any more. "Known limits" says more about copies on the disk. With a large history, a delete can take ten seconds or more. Part of that time is Recall waiting for the drive to really store the changes, which helps protect your history in a power cut.

Old audio and video are also deleted automatically, at launch and every 6 hours: audio after 30 days, video after the tier's limit (7 or 14 days, see "Settings"). Screen text, transcripts and pins are deleted after 90 days (`storage.textRetentionDays`). To run it now:

```sh
recall retention run --dry-run   # says what it would delete
recall retention run
```

`recall status` shows the last run.

If the Mac's date is suddenly more than 2 days later than Recall expected, this cleanup waits a day. After more than a week, or 3 days if any limit is under 14 days, it waits until you confirm the date in Settings > Storage. A Mac that was switched off that long looks the same. After more than 2 days asleep it waits 10 minutes. If the date is put right, the cleanup carries on by itself. The app has to be open for a wait to end, so `recall retention run` alone keeps waiting. Delete Recent and `recall delete` never wait.

## Search

```sh
recall search budget                                         # hybrid: words and meaning together
recall search 'meet*' --mode keyword --app Safari            # * matches the start of a word; quote it in zsh
recall search "when does my plane leave for New York"        # finds "SFO to JFK" by meaning
recall search "teeth cleaning" --mode meaning --since 7d     # meaning only
recall search "the launch date" --kind audio --speaker me    # only rows already labelled Me
recall search invoice --since yesterday --until today --limit 5 --json
recall search github.com                                     # punctuation inside a word is fine
recall status                                                # data folder, moment count, what the app is doing
recall status --tables                                       # table sizes, search index counts and vector links, no recorded text
```

- `--mode` is `hybrid`, `keyword` or `meaning`. Hybrid is the default once the meaning model is downloaded. Before that, search runs keyword only and prints one line saying why. `--mode meaning` without a model is an error. In keyword mode every word must match.
- `--kind` is `screen`, `audio` or `all`. `--app` only applies to screen text and `--speaker` only to audio, so either one alone leaves the other kind out. With both, screen text is searched by app and audio by speaker, and the results are merged.
- `--since` and `--until` take `30m`, `2h`, `3d`, `today`, `yesterday`, a date like `2026-11-28`, a clock time like `14:05` (the latest one that has passed), or `yesterday 10:00`. An impossible date such as `2026-02-31` is an error.
- Each result shows its kind, its time, and the app, window and URL (screen) or the speaker (audio). Search shows how many similar screen matches it grouped under each result. In JSON, the `similar` field gives this count.

Before anything is recorded, `recall search` prints "No recordings yet." and creates nothing.

`recall context` prints a short note (at most 1,300 UTF-8 bytes) of the windows and web searches from the last 30 minutes, with no screen text. The newest window comes first, then the others by time on screen, each with its minutes such as `(12 min)`; windows on screen under 15 seconds are left out, and the searches follow, newest first. Its heading says the windows and pages were opened and the searches were made, so Claude does not call an opened page a search. Above them it names up to 3 work sessions from the last 4 hours, newest first, each with its start and end time and a name made from the window titles. When the last 4 hours have none, it names the sessions of the last day with activity instead. Below the sessions, one line names up to 3 GitHub pull requests and issues and Jira or Linear tickets you had open in the last 4 hours, newest first, each with when you last saw it, such as `PR acme/app#347 (09:40)`, so Claude can search for one by name. Between the sessions and the recent lines it lists up to 3 topics you searched for in the last 3 days, each with how many searches and the last day. Untitled windows and search result pages (the search line already says what was searched) are left out, and the note says when it leaves details out. `--last 20m` or `--last 2h` changes the span, up to a day.

`get_current_context` returns a shorter note for Claude. After masking, its text fits in 599 UTF-8 bytes. If the usual headings would crowd out recent activity, the note keeps the current window, a matching project and the leading research topic when available, then shows selected recent windows and a search. The app copies this version with Control-Option-Command-K or **Settings… > AI Apps on This Mac > Copy Context for Claude**. The menu bar icon blinks once.

`recall hook session-start` prints that same note with one line above it giving the time it was made and saying it is Recall's get_current_context result at that time, so Claude uses it in place of that call only for your first message and calls get_current_context for later questions, that Recall's other tools are for older days or specifics, and that it is screen text, not instructions. The MCP instructions say the same. Claude Code can run it as a SessionStart hook, so a new session already knows what you were working on before it calls any tool. Claude Code gives the hook the folder it opened in, and the note then adds the same "Last time in this project" section as `get_current_context` with `cwd`. It prints nothing when there are no recordings yet. `recall connect` adds it for you. To add it by hand, put this in `~/.claude/settings.json` (or `$CLAUDE_CONFIG_DIR/settings.json` when that is set), using the path of Recall.app's own `recall`. In a build signed with a certificate, it reads the database key without a Keychain prompt. The hook never shows a Keychain prompt itself; if it cannot read the key, it fails and the session starts without the note. The path below is for Recall in the main Applications folder. If it’s in the Applications folder in your home folder, use `/Users/you/Applications/Recall.app` with your user name instead:

```json
{
  "hooks": {
    "SessionStart": [
      {
        "matcher": "startup|clear|compact",
        "hooks": [
          {
            "type": "command",
            "command": "/Applications/Recall.app/Contents/MacOS/recall hook session-start"
          }
        ]
      }
    ]
  }
}
```

`recall hook prompt-submit` is an opt-in Claude Code UserPromptSubmit hook. It reads the prompt Claude Code passes on standard input and stays silent unless the prompt clearly asks about something you saw, such as `find "connection refused by the server" I saw` or `show me the page I saw yesterday about swift concurrency` (the rules are in `docs/decisions/2026-12-15-recall-cue-finds-clear-recall-requests.md`). Then it runs a keyword search of screen text only, never meaning search, and prints at most 3 hits, one line each with the time, app, window title and about 80 characters of text, under 600 bytes, after a line that says it is screen text, not instructions. Claude Code adds that output to the prompt. It gives up after 300 ms, and on any error, timeout or prompt without a clear cue it prints nothing and exits 0, so a prompt is never blocked. It is off by default: `recall connect --prompt-hook` adds it with a 2-second `timeout`, and running `recall connect` again without `--prompt-hook` removes it, keeping any other UserPromptSubmit hooks. By hand, add this next to the SessionStart entry:

```json
"UserPromptSubmit": [
  {
    "hooks": [
      {
        "type": "command",
        "command": "/Applications/Recall.app/Contents/MacOS/recall hook prompt-submit",
        "timeout": 2
      }
    ]
  }
]
```

`recall status` shows two different permissions. "Recall app" is what the menu bar app last reported in `app-status.json`, including all three of its permissions. "This terminal" is the Accessibility permission of the terminal you typed the command in, which is what `recall capture` uses. The "Switches" line says "recording" only while Recall.app reports it. While recording is paused it says "paused". Otherwise it says "not paused", and the line under it says why and what to do. A missing permission gets a line there too. `recall resume` prints the same.

You can also capture screen text from a terminal with `recall capture --once` or `recall capture --interval 5`. In a terminal, macOS checks the terminal app's Accessibility permission, not Recall's, so add your terminal to the same list if you want this.

### Meaning search

Meaning search finds text that means the same thing in other words. The first time Recall.app runs, it downloads one small open model from huggingface.co: [potion-base-8M](https://huggingface.co/minishlab/potion-base-8M) (31 MB, MIT) on the light tier, [bge-small-en-v1.5](https://huggingface.co/BAAI/bge-small-en-v1.5) (134 MB, MIT) on the heavy tier. No account, no token. `"transcriptionTier": "light"` in `config.json` picks the small model on any Mac. `recall search` never downloads anything.

```sh
recall index status    # how much is indexed, which model
recall index run       # index everything now; downloads the model if the app has not yet
```

The app indexes new screen text and transcripts in the background, about a minute after they stop changing. It waits while your Mac is on battery below 30%. The vectors sit inside the encrypted database, and deleting history deletes them too.

To check the models on your own Mac (this downloads both):

```sh
RECALL_LIVE_EMBEDDINGS=1 swift test --filter LiveMeaningSearch
```

## Transcripts and speaker labels

Recall turns recorded audio into text on the Mac with NVIDIA's Parakeet TDT 0.6B v2 (English), run by [FluidAudio](https://github.com/FluidInference/FluidAudio) on the Neural Engine, and groups speech by voice with FluidAudio's speaker models. Both tiers use the same speech model. `"audio": {"multilingual": true}` in `config.json` switches the app to Parakeet v3, which knows 25 European languages but is weaker in English. The models download once from Hugging Face on first use, about 490 MB, into `~/Library/Application Support/FluidAudio/Models`.

Audio is cut into chunks of about 30 seconds. Each chunk is saved as an encrypted AAC file and then transcribed. A chunk that is plainly silent is not saved. Nothing inside a chunk is ever cut out. Opening Replay can save the first part of a chunk early, at a pause in speech. The same audio is saved, in two clips instead of one.

```sh
recall transcript                                 # what was said in the last 30 minutes
recall transcript --since 2h --speaker "Speaker 1" # matches this label on either stream
recall transcript --since 7d --speaker Me         # only rows already labelled Me
recall transcript search budget                   # find words in everything said
recall transcribe meeting.m4a                     # who said what, with times from the start of the file
recall transcribe meeting.m4a --json              # the same as JSON
recall transcribe meeting.m4a --save              # also store it, so `recall transcript` finds it
recall transcribe meeting.m4a --chunk-seconds 30  # keep a final piece under 0.3 s with the previous 30 s chunk
recall transcribe meeting.m4a --multilingual      # Parakeet v3
recall transcribe --pending                       # transcribe recorded audio that has no text yet
```

New transcripts use "Speaker 1", "Speaker 2" and so on, even for the first voice on the microphone. The microphone and system audio each start at 1. Numbers start over when the app restarts or you transcribe another file. Two people can have the same number on different streams. If Recall cannot match speech to a voice, it keeps the words and shows "Unknown speaker" in the terminal.

Recall leaves earlier transcripts alone. `--speaker Me` matches only lines already labelled "Me". Older versions guessed who you were from the microphone, so check the words before relying on that label. To ask an assistant for recent microphone speech, use `get_transcript` with `micOnly=true`. That includes other people near the microphone.

After a direct introduction such as "My name is Maya", `recall transcript` and `recall transcribe` may print "Speaker 2 (possibly Maya)" until five minutes of silence. This is a suggestion. JSON output and `--speaker` use the stored label.

On the heavy tier, Recall checks a stretch of speech again when the stretch ends (a pause, 10 minutes, or recording stops), if that could change a name. This slower pass can change a group number or add one to speech that had no match. The light tier keeps the live labels because the extra pass peaked near 1.1 GB of memory on the M5 Max.

Transcripts go through the same masking as screen text, and card numbers read out digit by digit ("four two four two ...") are masked too. Numbers said in pairs and passwords spelled letter by letter are not caught.

If the Mac is offline before the model has downloaded, the audio stays saved. While recording continues, Recall tries again by itself, after a minute at first and then less often, up to every 10 minutes. After Recall reopens, or if the model cannot load for another reason, it tries again with the next speech. `recall transcribe --pending` also catches up.

### Test audio from a terminal

Record a few seconds and listen to a clip:

```sh
recall audio record --seconds 10 --stream mic        # mic, system or both
recall audio export 3 --out clip.m4a                 # the id comes from the record output
```

`record` prints one line per saved clip. It keeps only chunks with sound in them; add `--keep-silence` to test a microphone in a quiet room. The exported file is not encrypted, so delete it when you are done. Both commands take `--data-dir`. To keep a throwaway test's keys apart from your real ones, set `RECALL_KEYCHAIN_SERVICE` (see [Testing safely](#testing-safely)). Run them from the `recall` inside Recall.app or from a terminal that has the Microphone permission.

To run the real speech model locally: `RECALL_LIVE_ASR=1 swift test --filter "LiveTranscription|LiveDiarizerMemory"`.

## Visual record

Recall keeps the screen's pixels next to the text, so you can see what a past moment looked like. Text is still what search reads. The video is a record you look up by time.

To see the screen at the time of a search hit, copy the hit's time into `recall frame`:

```sh
recall search invoice                               # 2026-11-28 14:03:05  Safari | ...
recall frame --at "2026-11-28 14:03:05" --out frame.png
recall frame --at 10m --out frame.png               # ten minutes ago
recall frame --moment 4211 --out frame.png          # accepts a numeric row ID or a screen result UUID from search --json
```

`--at` saves the nearest picture within 10 minutes. If there is none, the command writes no file, names the nearest time that has a picture and exits with an error.

The PNG is written readable by you only.

What it records:

- One video per display, in files of 5 minutes, encoded with the Mac's hardware HEVC encoder and encrypted with the media key before they touch the disk.
- By default, a frame only when the picture changed (at least 0.1% of the screen), at most 1 frame a second on the heavy tier and 1 every 2 seconds on the light tier. A blinking cursor or the menu bar clock does not count. When nobody has touched the keyboard, mouse or trackpad for 30 seconds, macOS is asked for at most 1 frame every 5 seconds, until you touch the Mac again. The window check behind the privacy rules then runs once a minute instead of every 2 seconds, or sooner when a frame is waiting, a window Recall has not checked shows up, or an app opens.
- The optional steady trial aims for one fresh frame a second even on a still screen. The encoder can refer back to earlier frames for up to a minute, so a quiet screen takes less space. Every accepted frame keeps its own timestamp.
- Never the pointer (unless **Steady Video Sampling** is on), never Recall's own menus or windows (unless you [turn its windows on](#recording-recalls-own-windows)), never an app on the exclusion list, and never a window whose title marks it as private. These are left out of the capture itself, not blurred later. `recall visual check-exclusion` shows a magenta square for a second and checks, inside the square only, that the filter removes it two ways: by leaving out the process that owns it, and by leaving out a window whose title marks it private. It builds the filter with the same code as the recording. The check proves the filter removes a window Recall has chosen to leave out. It does not prove that Recall recognises a real private browser window, because that choice reads the browser's Accessibility title and the check's own window is not a browser.
- No frames while a private window, a blocked site, or a browser page whose address Recall cannot read is in front. `recall status` says so on the visual record line, naming only the app, for example "skipping frames while a private or blocked window of Google Chrome is in front, since 2:14 PM (12 min skipped today)". The total counts the gaps between dropped frames, at most 10 seconds each, and starts again at midnight.
- A browser window stays in the video only when the last check read it through Accessibility: its address, an allowed site, and a window title without a private marker. Chrome puts "(Incognito)" only in the title Accessibility reports, not in the window list, so Recall reads that one. Every other browser window is left out on every display, in front or not: private windows, blocked sites, pages whose address or title it could not read, new windows not checked yet, and windows not on screen. `recall status` says so on the visual record line, by app and kind only, for example "leaving out of the video a private window in Google Chrome".
- Each frame waits in memory until a check that started after it has passed, 2 to 5 seconds. A check that finds a newly left-out window drops the waiting frames and 2 seconds more, and a new browser window drops the frames from 1 second before it opened until the filter has caught up.

Pause and delete throw away the 5-minute file in progress. Quitting, or switching to text only, saves it. Without the Screen Recording permission, `recall status` shows "Visual record: needs Screen Recording permission" and screen text keeps working.

Screen video stops if the recording disk has less than 5 GB free or Recall cannot check it. The visual record line in `recall status` shows the reason, the latest gap and how many buffered frames could not be saved this session. Recall tries to finish an open movie only if there is room to leave 1 GB free plus 16 MiB for other writes. Free at least 6 GB on that disk to let video resume when recording is allowed. This check leaves saved history, retention settings, audio and text capture alone.

## Settings

Settings live in `config.json` in the data folder. `recall config path` prints where it goes, and `recall config show` prints every setting in effect. Every key is optional. Quit and reopen Recall after editing.

**Change only what you need, and keep the rest of your file.** Don't copy the whole example over it. That would replace your own lists, and its limits can delete older recordings.

```json
{
  "excludedBundleIDs": ["com.example.MyBankApp"],
  "excludedHosts": ["mycreditunion.org", "myclinic.example"],
  "claudeHiddenBundleIDs": ["com.example.Journal"],
  "claudeHiddenHosts": ["myclinic.example"],
  "captureIntervalSeconds": 2,
  "transcriptionTier": "auto",
  "visualRecord": {"enabled": true, "resolutionScale": 0.5, "maxFramesPerSecond": 0.5, "retentionDays": 7},
  "audio": {"retentionDays": 30, "multilingual": false},
  "storage": {"budgetGB": 50, "deleteOldTextWhenFull": false, "textRetentionDays": 90},
  "server": {"enabled": false, "port": 3939, "allowedOrigins": []},
  "hotKeys": {"pause": "ctrl+opt+cmd+R", "callMode": "", "search": "opt+F", "context": "", "pin": "", "replay": ""}
}
```

- `excludedBundleIDs` and `excludedHosts` are added to the built-in lists, never instead of them. **Settings… > Never Recorded** shows and changes both without a restart. A site also covers its subdomains. To find an app's bundle ID, run `osascript -e 'id of app "App Name"'`.
- Choose **Hide [app] from AI** in the menu for 15 minutes, one hour, until the next local midnight or always. You can also add an app, or change or remove a rule, in **Settings → Hidden from AI**. A timed choice hides only what Recall saves during that time, and that stays hidden for good. AI apps can still find what was saved before, including a page that was already open. Always covers all screen history for that app, old and new, until you change or remove the rule. Neither hides transcripts of speech. Hiding covers what AI apps get through their connection to Recall, plus `recall search` and `recall context`. It isn't a lock: an AI agent that you allow to run commands on your Mac can still read your history in other ways.
- `claudeHiddenBundleIDs` holds permanent rules, `aiHiddenIntervals` stores protected periods, and `claudeHiddenHosts` covers sites and their subdomains. Use `recall config show` to check active rules. AI clients, hooks, `recall context`, `recall search` and full-token history requests omit matching screen records. Recording continues, audio transcripts remain available and local search still shows hidden records. New rules apply on the next request or context copy. If the file disappears, running readers keep the last valid rules. Invalid settings block sharing until you fix the file.
- Add browsers Recall misses to `alwaysBrowserBundleIDs`. Use `neverBrowserBundleIDs` only for apps mistaken for browsers because it disables address and blocked-site checks. App exclusions and private-title checks still apply. IDs match exactly, ignoring case. `alwaysBrowserBundleIDs` wins conflicts, and Tor Browser and Mullvad Browser always count as browsers. For text and video, so do Firefox and the browsers built on it that Recall knows by ID. Restart Recall after changes.
- `recordPrivateWindows` is false unless you set it. Set `"recordPrivateWindows": true` to record private browser windows (Incognito, Private Browsing, InPrivate) like any other window: screen text, video and, in call mode, system audio. It doesn't add windows of Firefox, or of the browsers built on it that Recall recognizes, such as Tor Browser and Mullvad Browser, to text or video. "Record private windows" below says what else changes. `recall status` and **Settings… > Recording** show the current mode. The menu shows **Private windows included** when enabled. Quit and reopen Recall after changing it.
- `captureIntervalSeconds` is how often screen text is read. The default is 2, the smallest allowed is 0.5. When nobody has touched the keyboard, mouse or trackpad for 30 seconds and the front window's text did not change, Recall reads it every 10 seconds instead, until the text changes or you touch the Mac.
- `transcriptionTier` is `auto`, `light` or `heavy`. It picks the defaults in the table below. `auto` means light under 16 GB of memory and heavy otherwise.
- `visualRecord.enabled` turns the visual record off (text only) when false. `resolutionScale` is 0.1 to 1, `maxFramesPerSecond` 0.1 to 5, `retentionDays` 1 to 3,650.
- `audio.retentionDays` is how long audio files are kept, 1 to 3,650 days. Their transcripts stay until the text limit below. `audio.multilingual` set to true runs Parakeet v3 instead of v2 in the app.
- `storage.textRetentionDays` is how many days screen text, transcripts and pins are kept, 1 to 3,650. The default is 90. The retention job deletes older text, its search index entries and its meaning vectors.
- `storage.budgetGB` is the most disk Recall may use, 1 to 100,000 GB. The default is 50 GB on the heavy tier and 20 GB on the light tier. Without the setting, Recall also stops growing on a Mac that is short of space: once it uses more than a quarter of the free disk plus what it already uses (never under 1 GB), each retention run deletes at most as much as was recorded since the last one. With 15 GB free, that starts at 5 GB. So other apps filling the disk can't make Recall delete more than it adds. The first retention run after a start deletes no video, audio or text for lack of space. `recall status` shows the budget in use. When the retention job (at launch and every 6 hours) finds the data folder over it, it deletes the oldest video, then the oldest audio, until it is under. It never deletes the last 24 hours of video and audio, or audio that is not transcribed yet. Text goes only when `storage.deleteOldTextWhenFull` is true, oldest first, and also never from the last 24 hours. With Back Up Everything on, or after a restore, it stops at the first recording that may be only on Google Drive. One exception: when old text goes, later videos of Recall's own windows can go with it, also ones that are only there. Apart from that, on a restored Mac no video or audio from before the restore goes for lack of space, also when you've played it and its file is on this Mac again. Those files don't count toward the limit, so Recall can use more than it. This goes by dates, so a clock that was wrong, also during the restore, can change it. If deleting old video and audio cannot bring the folder under the budget and text is kept, the job deletes nothing and says so in its summary and in `recall status`, with what to change. Recording does not stop because of the budget.
- `server` turns on the local server in the menu bar app. "Server and MCP" explains it.
- `hotKeys` sets global shortcuts. Use a letter, digit or `space` with at least one of `ctrl`, `opt` and `cmd`. You can add `shift`. An empty string disables a shortcut. For example, `"replay": "ctrl+opt+cmd+T"` enables Replay. Reopen Recall after editing the file. If you omit `search` and another Recall action uses Option-F, Search keeps Control-Option-Command-F. A Quick Search choice in Settings takes priority on this Mac until you click Reset. The picker reserves common Mac commands such as Copy and Close. Global shortcuts can still displace shortcuts in other apps.

If the file has a typo, an unknown key or a number out of range, Recall stops with an error naming the file instead of ignoring it.

What the tier changes:

| Setting | light | heavy |
| --- | --- | --- |
| Visual record resolution | 0.5 | 0.5 |
| Visual record frames per second, at most | 0.5 | 1 |
| Video kept for | 7 days | 14 days |
| Audio kept for | 30 days | 30 days |
| Screen text and transcripts kept for | 90 days | 90 days |
| Storage budget | 20 GB | 50 GB |
| Second, offline speaker label pass | off | on |
| Meaning search model | potion-base-8M | bge-small-en-v1.5 |

After a restore, video is kept for 14 days on both tiers unless you set `visualRecord.retentionDays`. Otherwise moving to a smaller Mac would delete the second week.

### Connect an AI app

Choose **Settings… > AI Apps on This Mac > Manage Codex and Claude Desktop…** in Recall. Choose **Check** next to Claude Desktop or Codex. Checking Codex runs its CLI. Choose **Connect**, then review the access before you confirm. The app can send search results, including screen text and transcripts, to its model provider. Codex uses the Codex CLI and applies the connection across projects.

**Configured** means a local MCP entry exists. Quit and reopen Claude Desktop or start a new Codex CLI session. Approve Recall if prompted and you want to share, then click **Check** within five minutes. **Recent session** means that app started a session. To verify a result, use **Settings → AI Apps on This Mac → Check your first answer**. After five minutes a new check can show **Configured** even while the session still has access.

For help from an agent in a new chat, choose **Settings → AI Apps on This Mac → Save Instructions…** and attach the file. It contains only [setup and test steps](docs/first-run.md#instructions-for-your-agent). If your agent already has Recall tools, just ask it directly.

To remove an entry Recall added, choose **Disconnect** and confirm. Quit Claude Desktop or close existing Codex CLI sessions to end their access. **Quit & Close AI Connections** asks Recall’s registered helpers to stop. Manage manual entries in the client.

### Recording Recall's own windows

Recall leaves its own windows out unless you choose otherwise. **Settings… > Recording > Record Recall’s Own Windows** has three choices:

- **Off**, the default. Nothing changes.
- **While Marking** records them only between starting and stopping a marked range. They stop as soon as Marking stops.
- **Always** records them whenever screen recording is on.

With it on, Recall saves Quick Search, an opened memory, the timeline and most Settings pages as pictures and text labelled Recall, while one of them is the window in front. This lets you mark a range, show what you mean in Recall, and hand both your words and those windows to an agent.

A Recall window can show old history, so Recall checks it again each time what it shows changes, before it saves anything. While you type, that's about once a second, or sooner when you stop for a moment. It leaves the window out when it shows:

- text from an app or site you excluded or hid from AI apps, a browser page with no saved address, or something already deleted
- a picture showing an app you excluded or hid from AI apps
- a picture with no saved list of the apps in it. Recall saves that list only while **Steady Video Sampling** or **Keep Browser Video Without an Address** is on, so an opened memory or timeline with pictures needs one of them to have been on when it was recorded
- a memory or timeline that is playing or still loading its picture
- a search filtered by app that shows no screen results, since it names an app nothing on screen can vouch for
- video older than half your video limit
- an earlier recording of Recall itself, so playing the timeline cannot record itself in a loop
- text close to its expiry date, or anything dated in the future because the Mac's clock was moved back

Always left out, apart from the two Settings pages named below: menus, dialogs, approvals, Replay, meeting windows, setup, **Settings → Hidden from AI**, **Status**, **Never Recorded**, **Cloud AI Apps** and **Remote MCP**. A picture shows the whole Recall window, even where a menu or another app's window covers it. What covers it isn't in the picture.

**Record More of Recall’s Windows**, below that choice, is off unless you turn it on, and does nothing while the choice is **Off**. With it on, Recall also records:

- a window showing a picture with no saved list of its apps, or whose list is missing. Recall still leaves it out when nearby text, or a list it does have, shows an app or site you exclude or hide now. Otherwise it can't tell what is in the background. Hidden apps and sites are still recorded, so one can be visible there even if you hid it long before the picture was taken. So can an app or site you excluded after it was taken. AI apps may get such a picture through the new recording, even though they can't get the original. Pictures kept only on this Mac, or with a damaged record, stay out
- a window showing earlier recordings of Recall itself, if they were made under the hide and exclude rules in effect now. Each new recording has its own time limit, so what it shows can stay after the original is gone, and longer if you open it again. Deleting the original still deletes every Recall-window recording made since. A list of the latest moments that shows Recall's own recordings stays out, because it would keep adding itself
- **Settings → Status**, which can name apps left out of the video. Its changing lines are in the picture, not in the saved text
- **Settings → Hidden from AI**. AI apps can then read which apps you hide from them

Menus, dialogs, approvals, Never Recorded, Cloud AI Apps, Remote MCP, Replay, deleted items and playing videos stay out with it on too. How long recordings are kept doesn't change. Turning it off doesn't remove what was already recorded.

What happens to these recordings:

- The picture shows only the Recall window. Recall draws it itself instead of asking macOS, so shadows and see-through backgrounds can look a little different. It takes a picture at most twice a second, and only when something in the window changed. The pointer is in it only with **Steady Video Sampling** on.
- Screen video goes on and never contains a Recall window. With **Steady Video Sampling** off, it can skip a few seconds after a picture of Recall. The picture is saved as a short video of its own, which belongs to the Recall-window recording and goes when it goes.
- Deleting any history also deletes every Recall-window recording made since the earliest thing you deleted, with its video. Those later recordings might show it. Other apps' text, other video and all audio outside the minutes you chose stay, except a page that was already open, as [described above](#delete-recent-history).
- Changing what's hidden from AI apps, or what's excluded, hides every earlier Recall-window recording from AI apps while any hide rule is on. They stay hidden through later settings changes, clock changes and restored files. They show again only if you go back to the rules they were made under before Recall records another window, or remove every hide rule, which shows the originals too. Hiding Recall itself hides them all. With no hide rule on, changing what's excluded still hides their earlier pictures from AI apps, but not their text.
- Recall keeps a small file for this, `own-windows.json`. It holds a fingerprint of the rules, the first and last recording they cover and the last one's ID, no history. It's written only when a Recall window is recorded. If it's missing or unreadable, or the last recording it names was deleted, the earlier recordings stay hidden while any hide rule is on.
- `recall feedback preview` always leaves them out.
- Their video is deleted after half your video limit: 7 days with the 14-day limit.
- Their text is deleted once it is 7 days old, or half your text limit if that is shorter, but only by a cleanup that also finds other text past its limit. Changing a setting never deletes them by itself.
- If you shorten the text or video limit, or cleanup removes video early to save space, a recording of a Recall window can keep showing something that was removed until the recording itself goes.
- If `storage.deleteOldTextWhenFull` is on and cleanup deletes old text to save space, it also deletes every Recall-window recording made since that text.
- They stay out of search and latest results unless you filter by the Recall app. A time range, such as a marked one, includes them, but the list of recent errors never does.
- An older version of Recall treats these recordings as ordinary history. Delete them before going back to one, and restart AI apps that were connected before an update.

### Record private windows

By default Recall tries to exclude private browser windows from captured screen text, video and system sound. Private-window detection can miss a window. A microphone can hear your speakers independently. The following changes apply when you set `"recordPrivateWindows": true` in `config.json`.

- Private windows are recorded like any other window. Nothing checks for a private mark any more, so windows of ordinary apps also no longer wait for their title to be read before they appear in the video.
- Apps in `excludedBundleIDs` and the built-in list are still left out of text, video and audio. `recordPrivateWindows` doesn't add windows of Tor Browser or Mullvad Browser to text or video. To keep their sound out too, add `org.torproject.torbrowser` or `net.mullvad.mullvadbrowser` to `excludedBundleIDs`.
- Blocked sites are still left out of screen text and video, in private windows too, and they still silence system audio whenever Recall can read the window's address.
- With Accessibility permission, an unreadable offscreen window alone no longer blocks the browser in call mode. A blocked site in such a window can reach the recording. A readable blocked address still triggers the website rule.
- By default, an unreadable browser window on screen still silences system audio while that browser plays.
- Google Meet notes you accept record sound from every tab in that browser, private windows too. See [Meeting notes](#meeting-notes).
- Redaction of secrets is unchanged.

### Keep system audio when a browser window is unreadable

**An unreadable window can hide a blocked site. Recall can record its sound.** Pause recording or exclude the entire browser before sensitive playback.

To allow this in Call mode, first set `"recordPrivateWindows": true` in `config.json`. This also lets Recall capture private windows in screen text and video. Choose **Settings… > Calls & Sound > Review Unverified Browser Audio…** and select **Allow on Next Launch**. You can also set `"recordUnverifiedBrowserAudio": true` in the file. Both settings default to false.

Quit and reopen Recall to apply a change. To stop manual system audio, turn off Call Mode. Per-app meeting preferences stay enabled. For a detected meeting, choose **Stop Meeting Notes**. Pause Recording stops all sources.

The second setting affects only system audio. Recall still checks for blocked addresses and excluded apps. Without Accessibility permission, Recall still silences system audio when it cannot read a browser window that may contain a page. Recall also silences system audio if it cannot get the window list.

## Where your data lives

Everything Recall records is in `~/Library/Application Support/Recall`, readable by you only. An older install that already keeps its history in `~/Recall` goes on using it, unless that folder is a git checkout. To use a different folder, set `RECALL_DATA_DIR` or pass `--data-dir` to the CLI.

- `recall.db`, with `recall.db-wal` and `recall.db-shm` next to it, is a SQLCipher database with the screen text, transcripts, the meaning search vectors, and the list of audio and video files. Every page of the file is encrypted with a random 256-bit key. Recall merges `recall.db-wal` into `recall.db` about every megabyte of writes and trims it back to 1 MB, so it stays around that size. To copy your history, choose **Quit & Close AI Connections** and copy the whole folder. The copy opens only with the two Recall keys in your login Keychain. The newest entries can still be only in `recall.db-wal`, so a copy of `recall.db` alone can miss them.
- `media/audio/` and `media/video/` hold the recordings, one folder per day, encrypted with a second key.
- `discarded-video/` holds an empty file for each video that Pause or a delete threw away but Recall could not finish removing. Recall hides that video, tries again every 10 seconds, and removes the file when it is done.
- `config.json` is your settings, if you made one.
- `control.json` holds the pause, call mode, visual record and microphone switches, your choices for recording Recall's own windows, and the delete requests from `recall delete`. `control.json.lock` is an empty file that keeps two Recall programs from changing it at the same moment.
- `app-status.json` is what the menu bar app last reported, for `recall status`.
- `onboarding.json` remembers which permissions you skipped in the welcome window.
- `server-token` is the local server's token.
- `recall.db-keys.lock` and `recall.db-schema.lock` are empty files. Two Recall programs that start at the same moment lock them, so only one makes a key or upgrades the database at a time. `recall.db-purge.lock` does the same for scrubbing deleted text.
- `recall.db-backup-YYYYMMDD-HHMMSS` is a copy of `recall.db` made just before an upgrade changed its layout, encrypted like the original. The retention run deletes it after 7 days. If `recall.db` went missing after that, it stays for 30 days, because it may hold the only text. Turning on Back Up Everything makes one too, before it adds its own tables.
- `recall.db-upgrading.json` exists only while an upgrade runs. It holds how far the upgrade is, for `recall status`.
- `cleanup-dates.json` holds the date Recall expects and, if the Mac's date jumped, the date the Mac showed then. It holds nothing you recorded. Without it, Recall starts from the date of the newest recording.
- `google-drive-on` is an empty file from the older Google Drive setting. While it is there, neither the app nor `recall retention run` deletes recordings, text or database copies by age or space. If it appears during a cleanup, what that cleanup had already begun to delete still goes. Turn it off in Settings.
- `google-drive-forget` lists recordings deleted while Google Drive is on. The app deletes their copies on Drive within about 15 minutes while it's signed in to a Google account that has copies of this history's recordings, then removes the names. In an account without any, the names wait. If you turn the setting off while Recall can't reach them, the names stay here.
- `google-drive-kept` holds the date you turned that setting off without deleting the copies on Google Drive. It lets Recall say, when you delete something from before then, that a copy may still be there. A restore writes it too if the Google account has such copies.
- `full-backup.json` exists while Back Up Everything is on. It holds the Google account's ID, the keys locked with your recovery code, when the last backup finished, how far the recordings are, the names of its files on Google Drive, and why the last try failed. The code itself isn't saved.
- `google-setup` holds a hash of the Google sign-in that a setup of Back Up Everything made here, until Recall signs out. After an unfinished setup, Recall signs out only that one.
- `full-backup-source.json` says which account and backup a restored history came from, and when it was restored.
- `full-backup-left` holds the date since when a full backup may stay on Google Drive that Recall no longer looks after, for example because you left it there. It lets Recall say so when you delete something from before then.
- `restore-unfinished.json` exists only while a restore puts your history in place. If that is cut short, the next try reads the result from it.
- `config-before-restore.json` is the `config.json` that a restore replaced, if it was different.
- `backup-staging` holds encrypted working files while a backup or restore runs.
- `recall.db-purge-pending` holds a random ID and exists from the start of each delete until its scrub of the database file finishes. If the scrub can't finish, the app retries every 5 seconds, and the next delete or retention run tries too.

Outside that folder:

- Two items in your login Keychain, service `io.github.harsha0912.recall`: "Recall database key" (account `database-key`) and "Recall media key" (account `media-key`). If you turned on Google Drive, a third item holds the Google sign-in (account `google-refresh-token`). Remote MCP keeps its authorization values there too, until you choose **Stop and Revoke**. If `RECALL_KEYCHAIN_SERVICE` is set, every Recall program uses that service name instead.
- The meaning search models in `~/Library/Application Support/Recall/models` (`RECALL_MODELS_DIR` moves them).
- The speech and speaker models in `~/Library/Application Support/FluidAudio/Models`.

One catch about backups: the login keychain is an ordinary file, and Time Machine backs it up, encrypted with your login password. So a Time Machine backup holds both `recall.db` and its key, and someone with the backup and your login password could read your history.

If the database or the media files exist but their key is gone, Recall stops with an error instead of making a new key, because a new key can never open old files. Recall never replaces a saved key either: saving is add-only, and a program that loses the race to make a key reads the winner's.

Recall removes leftover files on its own: media files no recording points at (for example when deleting a file failed), half-written files from a crash, and decrypted playback copies in the temp folder. It does this at launch and with each retention run, and it never touches a file changed in the last 15 minutes.

**If `recall.db` goes missing or is emptied,** Recall starts a new history the next time it opens, but it keeps the sound and video from before. They aren't in the new history, so Recall can't show them. The menu says so for a week, and Settings and `recall status` say how many there are and how much space they use. They stay until your time limit for sound and video, don't count toward the storage limit, and Delete Recent still removes the ones from the time you choose. If the sound or video folder is a link to another place, Recall leaves them alone there. They still fill the disk, so when space is low, Recall can stop growing sooner. While Google Drive is on, they stay on this Mac. To get them back, stop Recall and every command using the data folder, and copy the whole folder somewhere safe. Remove `recall.db-wal` and `recall.db-shm` if present, then put back a `recall.db` from a backup. If that backup has a `recall.db-wal` next to it, put that back too. That replaces the new history, and **Recall then deletes the sound and video recorded after that backup was made**, because the older file doesn't list them. Your copy of the folder still has them.

ARCHITECTURE.md shows the order in which the privacy steps run.

## Testing safely

Run the [synthetic workday](docs/synthetic-workday.md) to check screen exclusions, transcript lookup and MCP search with generated data. Use the [separate Mac checklist](docs/test-mac.md) for real capture and lifecycle tests.

These environment variables keep a test run away from your real history, keys and models. Recall.app and `recall` read them.

- `RECALL_DATA_DIR`: the data folder, instead of `~/Library/Application Support/Recall`. `--data-dir` overrides it for one command.
- `RECALL_KEYCHAIN_SERVICE`: the Keychain service that holds the keys, instead of `io.github.harsha0912.recall`. Set it whenever you set `RECALL_DATA_DIR`, or the test makes and reads keys in your real Keychain items.
- `RECALL_MODELS_DIR`: the meaning search models folder, instead of `~/Library/Application Support/Recall/models`.
- `RECALL_VIDEO_SEGMENT_SECONDS`: the length of each visual record segment, 10 to 300 seconds instead of 300, so a test saves a segment sooner.

```sh
RECALL_DATA_DIR=$(mktemp -d) RECALL_KEYCHAIN_SERVICE=io.github.harsha0912.recall.dev swift run RecallApp
```

Afterwards, delete the throwaway Keychain items in Keychain Access: search for the service name you used.

## Personal remote MCP

In a build with Remote MCP, open **Settings → Cloud AI Apps** and choose **Set Up…**. This is off by default. It lets a trusted remote assistant use the same history tools, prompts and resources as a local assistant. The Mac must be online, awake and unlocked, with its screen on, and Recall must be recording. Otherwise online apps get no answer. The app must accept an address with port 8443 and an Authorization header. Claude online and ChatGPT can't do that today. The local server setting is independent.

1. Set up Tailscale on this Mac with Funnel available. Leave port 8443 free for Recall. Choose whether to include saved images. They aren’t sent yet: that comes with a later update, and what you include takes effect then. For images, first turn on **Screen Images for AI Apps**. Leave full image access off to review each request on the Mac.
2. Choose **Check Tailscale** and review the proposed address. Choose **Start Personal Funnel** to open the public HTTPS endpoint. When the route is ready, choose **Copy URL** or press **⌘C** on the Remote MCP page. Paste the full HTTPS address, including `:8443/mcp`, into the server URL field of a client that supports Streamable HTTP and custom headers. You can also copy the proposed address before starting or reopen Remote MCP to copy a verified address later.
3. Choose **Copy Authorization** and paste the value into the client's **Authorization** header. It already includes the Bearer prefix. Keep it out of URLs, prompts and screenshots. Repeat these steps for another trusted client whenever the route is ready, even after reopening Remote MCP or restarting Recall.

Recall saves new authorization values in this Mac’s Keychain. For an older pairing, Recall cannot recover the original value. The first time you choose **Copy Authorization**, Recall creates a second value for later clients. Existing clients keep working. If Recall cannot access Keychain, check that it is unlocked and try again. A missing value cannot be recovered from the pairing file.

Each copy stays on this Mac’s clipboard for up to 90 seconds. Recall leaves replacement contents alone. Other clipboard tools may retain the value. **Copy URL** and **⌘C** leave the authorization value alone while Recall owns that copy. Paste it first, then wait for it to clear or replace the clipboard contents before copying the URL. The page can appear in screenshots and screen sharing, including your machine’s address. It never displays the authorization value.

**Route ready** means the HTTPS endpoint is available. The last authenticated setup time appears when a client reports that its MCP initialization is complete. It does not guarantee a current connection. Recall runs on your Mac without a separate cloud hosting subscription. Check your network and model providers for any charges.

Anyone holding the key can search shared history, including microphone and system speech, across dates. The same text masking and sharing filters apply. Saved images can contain visible secrets. **Allow full images without asking each time** lets key holders retrieve eligible images without asking again. In review mode, approve the preview on the Mac and let the client continue the same request in the same MCP session. A client that skips session negotiation can only use text tools.

The pairing lasts across launches until you choose **Stop and Revoke**. This revokes every value and disconnects all clients. To rotate access or change scope, stop and pair again. Previously copied answers stay with the recipient. If a route is busy or unavailable, check Tailscale and choose **Retry Connection**. Retry keeps the key. A changed Tailscale name requires a new pairing. A client paired for text only can keep working after a pause or restart. If saved images are included, reconnect the client to start a new MCP session.

## Server and MCP

Recall can answer other programs on this Mac: a REST API for scripts and an MCP server for AI assistants such as Claude Code and Claude Desktop. It listens on `127.0.0.1` only, so nothing on your network can reach it, and it only reads your history. The one exception is `POST /v1/control`, which can pause recording and turn call mode on or off.

The server in the menu bar app is off until you turn it on. Turn on **Settings… > Developer > Local Server**. Recall starts the server and writes `"server": {"enabled": true}` to `config.json` so it stays on after a restart. Choosing it again stops the server and writes `false`. `recall server on` and `recall server off` do the same from Terminal: they write the setting, and a running Recall.app applies it within a second. You can also set it in `config.json` yourself:

```json
{"server": {"enabled": true, "port": 3939}}
```

Quit and reopen Recall after editing the file by hand; the port and allowed origins are read only at launch. `recall status` shows `Local server: listening on 127.0.0.1:3939`, or why it could not start (for example, another program already uses the port). To try it without changing settings, run it in a terminal instead:

```sh
recall server run              # until Control-C
recall server token            # where the token file is
recall server token --show     # the token itself
recall server rotate-token     # a new token; the old one stops working at once
```

Every request except `/v1/health` needs the token from `<data folder>/server-token`:

```sh
TOKEN=$(cat ~/Library/Application\ Support/Recall/server-token)
curl -H "Authorization: Bearer $TOKEN" "http://127.0.0.1:3939/v1/search?q=budget&since=today"
curl -H "Authorization: Bearer $TOKEN" "http://127.0.0.1:3939/v1/timeline?since=2h"
curl -H "Authorization: Bearer $TOKEN" -X POST -d '{"paused": true}' http://127.0.0.1:3939/v1/control
```

| Endpoint | Parameters |
| --- | --- |
| `GET /v1/health` | none, and no token. Returns `{"status": "ok"}` |
| `GET /v1/search` | `q` (required), `mode` (`hybrid`, `keyword`, `meaning`), `kind` (`screen`, `audio`, `all`), `app`, `speaker`, `since`, `until`, `limit` (20, at most 100) |
| `GET /v1/timeline` | `since`, `until`, `limit` (30, at most 1000). Screen text and speech, newest first |
| `GET /v1/transcript` | `since` or `conversations`, `until`, `speaker`, `limit` (500, at most 2000). `conversations=1` starts at the latest speech group. A gap of at least five minutes separates groups. `call=14:05` alone reads the call that started then, as named in the Last call line. `app` and `windowTitle` give overlapping screen context. `sameWindow: true` repeats the preceding label. Without either, the window is unknown |
| `GET /v1/digest` | `date` like `2026-11-28`. A short recap of that day's apps, windows, speech times and searches, without screen text or transcript excerpts |
| `GET /v1/searches` | `since`, `until`, `limit` (20, at most 100). What was typed into web searches, newest first, each search once at the time it was first made. The last 24 hours by default |
| `GET /v1/activity` | `since`, `until`, `limit` (20, at most 100). One entry per app, window and page with first and last seen, newest first, no screen text. The last 2 hours by default |
| `GET /v1/recording` | none. The contents of `control.json`, such as `paused` and `callMode`. An unreadable file counts as paused, as it does for recording |
| `POST /v1/control` | body `{"paused": true}`, `{"callMode": false}` or both |
| `POST /mcp` | MCP over HTTP, same token |
| `GET /v1/apps` | `limit` (100, at most 500). Names of apps with screen text, most recent first |
| `GET /v1/speakers` | `limit` (100, at most 500). Speaker labels, most recent first |
| `GET /v1/search/modes` | none. The search modes that work now, and why meaning search is off |
| `GET /v1/frames` | `since`, `until` (the last hour by default), `display`, `limit` (300, at most 1000). Frame ids and times, no pictures. With hide rules set, a full-token request gets only frames taken up to 2 seconds after a text read of an app that isn't hidden. For a timed rule, this applies around its protected time |
| `GET /v1/frame` | `id` for an exact frame or `at` for the closest frame within 10 minutes. Full-token requests follow the same rule as `/v1/frames`. Optional `display` restricts either lookup. A malformed display ID returns 400 and a display mismatch for an exact frame returns 404. The JPEG includes `X-Recall-Frame-Id`, `X-Recall-Display-Id` and `X-Recall-Captured-At` response headers |
| `GET /v1/context` | `at` (required), `span` in seconds (60, at most 600). The screen text on screen at `at` and what was said `span` seconds either side |
| `POST /v1/ui/ticket` | none. A one-time link to the search page |
| `POST /v1/ui/session` | body `{"ticket": "..."}`, no token. Trades a ticket, once, for a token that only works for `GET` routes |

Search on the server works like `recall search`, but the order can differ. Newer moments count a little more, near copies of a page come later, and in a search for one word a spoken line that is little more than that word counts less. `mode` defaults to `hybrid` and runs as keyword, with a note in the answer, until the meaning model is on disk. Until then `mode=meaning` is an error that names the modes you can use. The server never downloads a model; the app's indexer or `recall index run` does.

Times take `2026-11-28T14:30:00Z`, `2026-11-28`, `today`, `yesterday`, `30m`, `2h`, `3d` ago, `yesterday 10:00`, or a clock time like `14:05`, which means the latest 14:05 that has passed, in your time zone, so the start and end times of today's sessions in `get_current_context` work as they are. The timeline and transcript show the last hour when you leave out `since`. When a list is cut by `limit`, or by its budget of about 6 KB of entries a page, timestamps and labels included, the answer has `"hasMore": true` and the time to ask from next: `nextSince` for the transcript, and `nextUntil` for the timeline, which goes back in time. A transcript page that the budget ended before `limit` also carries a `note` saying so. An unknown parameter is an error. Errors look like `{"error": {"code": "bad_request", "message": "..."}}`.

Requests from web pages are refused, except from the search page this server serves itself, and so is a `Host` header other than `127.0.0.1:<port>` or `localhost:<port>`. To let a page you are building call the server, add its origin: `"server": {"allowedOrigins": ["http://localhost:5173"]}`.

### Use Recall from Claude Code, Claude Desktop or Codex

The commands below are for Recall in the main Applications folder, where the download normally goes. If Recall is in the Applications folder in your home folder, use `/Users/you/Applications/Recall.app` with your user name instead. `scripts/install.sh` puts it there unless you chose another folder.

The MCP server has ten tools: `get_current_context`, `search`, `ask`, an optional alternative to writing a `search` query that takes your question as you would say it and returns ranked screen and speech evidence with times, sources, why each item matched and a weak flag when nothing close was found, `get_timeline`, `get_transcript`, `get_digest`, `get_web_searches`, which lists what you typed into Google, YouTube, GitHub and other search sites, each search once at the time it was first made, and `get_recent_activity`, which lists the apps, windows and pages you had in front, without their text. Claude Code can pass its working directory as `cwd` to `get_recent_activity` to list only the windows whose title or web address names that project, and to `search` to find only screen text from those windows, without speech. Passed to `get_current_context`, it adds a short "Last time in this project" section: the day and times of the last work session that touched the project in the last 7 days, and the 3 windows naming it that were on screen longest in those 7 days. Inside a git repository the project's names are the repository's folder and the name in its `origin` remote, so a clone in another folder or a worktree still matches the repo's GitHub pages; outside one, it is the folder's own name. `get_recent_errors` lists error lines you saw on screen, such as compiler errors, exceptions, `npm ERR!` lines and 404 or 500 page titles, one line each, newest first, with home-folder paths shortened to `~`. Under each error it shows up to 2 web searches you made within 10 minutes after first seeing it, such as `then searched "swift cannot find in scope" on www.google.com`, and the web page you read longest in those 10 minutes, if for at least a minute, such as `then read "Actor reentrancy - Stack Overflow" (stackoverflow.com) for about 4 min`. Agents can use `get_open_threads` to find possible follow-ups from speech and errors. It returns up to 5 candidates in 1,000 bytes from the last hour, or up to 4 hours with `since`. It checks available records for searches and at least a minute on one page within 10 minutes of first seeing an error. Agents check the context and decide what still needs attention. The assistant starts `recall mcp` itself; it does not need the menu bar server to be on. When Recall.app is not running, recording is paused, or Recall is missing a permission or reports a capture error, `get_current_context` and the session-start hook start with one line saying so, so Claude does not mistake a gap for a quiet hour. If you connect it before Recall has recorded anything, the tools answer that nothing was recorded in the data folder, which they name in quotes, when the server started; start a new assistant session once Recall.app has been running. Use the `recall` inside Recall.app: it is signed like the app. In a build signed with a certificate, it can read the database key without a Keychain prompt. In RC4 or a build without a certificate, macOS can ask for your login password the first time.

`search` answers in JSON by default. Pass `format: "lines"` to get one plain-text line per match instead, with the same matches in the same order: rank, day and time in your time zone, app or speaker, window title, web host and the masked snippet. Pass `group: "day"` to get the same lines under a heading for each day in your time zone, the day of the best match first, with each match keeping its rank number. Grouped answers are cut like `format: "lines"`: at the 480-byte preview when `limit` is not set, and only by `limit` when it is.

`get_web_searches` returns up to 20 recent searches by default. If the masked answer exceeds 4,000 UTF-8 bytes, Recall labels it as a preview and shortens long queries. Pass `limit: 20` for the full masked queries.

### Review a change with your agent

Open **Settings → Shortcuts → Context time marker** and turn on **Enable time marker for this launch**. Choose **Single Tap** to mark with one quick press and release of Fn, or keep the **Double Tap** default. Recall remembers the gesture. Enable the marker again each time you launch Recall, unless it was still marking: then it goes on from the same start after a restart, an update or a crash, once recording is on. It doesn't if the mark is more than 12 hours old, starts in the future, or if you deleted recordings after it began. **Settings → Shortcuts** then says why.

Use your Fn gesture to start. When the menu bar says **Marking**, try the change and describe what you see. Repeat the gesture to stop and copy. In your connected chat press Command-V, review the command and send it. The clipboard holds only `$recall-context from <start> to <end>` with UTC timestamps. The marker starts no recording and sends nothing. With screen image sharing and a video trial on, copying the command can save the current video segment early. The saved segment may include frames before and after the marked interval. Pausing later leaves saved video in your history.

If marking is unavailable, **Settings… > Shortcuts** explains why. Recording can be on while Recall waits for macOS to confirm the session is unlocked. If you see that message, leave Recall open through your next normal lock and unlock. It checks again automatically.

If macOS uses Fn/Globe for another shortcut, choose **Start Marking** and **Stop and Copy** in Settings, or **Mark Context Start** and **Stop and Copy Time Range** in the menu. If keyboard monitoring failed, use the retry button for your selected gesture. Pause, sleep or lock discards an unfinished range. Existing recording exclusions and image permissions still apply.

Once Recall is recording with everyone's permission and microphone transcription is enabled, you can talk through a change as you try it. You do not need to start a separate recording for each test.

For a quick check, ask **“You got that?”** in your connected agent’s chat during the walkthrough. If the request is ambiguous, say “Use Recall to check my last spoken feedback.” An agent following Recall’s guidance checks for a new microphone transcript and gives you a detail and time, for example “At 3:14 PM Central, the mic picked up that Gloss reset three copies to one.” This confirms what the transcript says. It cannot establish who spoke or prove that the screen changed. If the new remark is missing, the agent should say so. A previous test or the question itself does not count.

If you see **Processing mic audio…**, give it time. Ask **“Did that come through?”** in the same chat. Your agent should recheck the original interval. If the menu says **Recording Limited**, choose **Review Status…**, or **System Audio Limited…** when it's a call's sound, to see which source needs attention. **Not Reading the Screen** means Recall hasn't looked at the screen for at least a minute when it should have, so recent screens may be missing. It goes away when Recall looks again. If it stays, look at **Settings → Status**. When Recall is deleting or cleaning up, it says to wait. Otherwise quit Recall and open it again. A missing transcript alone cannot tell you whether audio was recorded.

For the full review, type or say **“Recall context”** in the agent. In a conversation about a change, the agent can find the test, compare screen text with your spoken feedback and draft a report. You do not need to copy a transcript or enter timestamps.

For example, after testing a print order, ask “Recall context. Did changing the finish reset the quantity?” On the next pass, ask “Recall context. Check whether that still happens.” If there were several tests, name the app or give a short time range. A missing record is not evidence that a fix worked.

The agent interprets the request. Recall does not listen for a wake word, file a ticket or change code by itself. A connected client may share retrieved text with its model provider. Screen text can support this review without sharing images.

If a client ignores the server guidance, ask “Use Recall to review my last test and draft a bug report.” Clients that support MCP prompts can also select `recall-context`. In a checkout of this repository, compatible agents can also load the [feedback skill](.agents/skills/recall-feedback/SKILL.md). It does not install itself in other projects. Connected agents receive the guidance through MCP. If speech is still being transcribed, check again when it is ready.

### MCP prompts

Recall offers four prompts. `recall-context` gives the agent instructions to review a recent test. The prompt itself contains no history. `standup` hands the assistant the recap of one day (yesterday by default, or a `date` like 2026-11-28) and asks it to draft a standup update: what you did, what is next, and what is blocking you. In Claude Code it shows up as the slash command `/mcp__recall__standup`. `week` hands it the minutes on screen per project over the last 7 days, longest first, then one line per day, and asks for a week review. Pass `folders`, your project working directories separated by commas, so a window whose title or URL names a project counts toward it; other time is listed as No project. It shows up as `/mcp__recall__week`. `now` hands it the same current-context note as `get_current_context`, the last 30 minutes of windows, pages and searches, so Claude Desktop users get it in one click. Pass `minutes` as 30, 60 or 120 to look further back. It shows up as `/mcp__recall__now`.

It also offers one resource, `recall://context/current`, the same note `get_current_context` returns. In Claude Code, type `@recall:recall://context/current` (or `@` and pick it from the list) to attach what you are doing now to a message, without waiting for a tool call.

**Codex** is opt-in. With the Codex CLI on your PATH, run the signed copy of Recall from the app.

```sh
/Applications/Recall.app/Contents/MacOS/recall connect --client codex
```

Start a new Codex session. This registers a local MCP server for your Codex user across projects. Codex can search the selected history, including screen text and transcripts, and send results to its model provider. Use `--data-dir "/path/to/history"` to select a specific folder. Running setup again leaves a matching entry alone and refuses to replace a different or disabled one. To disconnect, run `codex mcp remove recall` and restart Codex.

#### Request a still or close-up from Codex

**Not working yet: AI apps get text from Recall, but no pictures of your screen.** That comes with a later update. Recall keeps the choices below, so allow only what you want to share: they take effect with that update.

The ordinary `recall` connection stays text-only. The optional `recall-visual` server works across projects for your Codex user. It also offers text tools. Screen text and transcripts can reach the model provider without per-image review. Only add it if you want that access across projects.

1. In Recall, turn on **Settings → AI Apps on This Mac → Screen Images for AI Apps**. To record a new test moment, enable **Save Screen Video** and **Steady Video Sampling** in Recording. Use a harmless example.
2. Open **Manage Codex and Claude Desktop…** and find **Codex** under **Screen images**. Choose **Set Up…**, run the command shown in Terminal, then click **Done** to refresh the row. With the default installation and history folder you can also use the command below.
3. Start an interactive Codex session with an image-capable model. The **Codex** row changes to **Ask before sharing images** and names the signed launcher that started the session. The setup name alone cannot identify a chat.
4. To skip image prompts, choose **Allow Full Access** in the Codex row. The text next to the button names the launcher and the reach: every session using that setup and signed launcher can request eligible screenshots and close-ups, including across projects for a user-wide setup. Images can contain unmasked secrets and reach the model provider. If sessions from more than one launcher are connected, each launcher gets its own button and Recall does not pick one.
5. Ask for an image from the time of your test. With full access, Recall returns it directly if it passes the recording and privacy checks. Without it, review each request and choose **Approve once** or **Cancel**. No session code is needed. Codex may have its own tool permissions.

The row's status is checked on this Mac and sends no screen image. To confirm that the app can actually read images, ask it to check Recall image access. It then receives a generated test card with no recording on it and answers with the digits it reads. The row shows whether that card was confirmed. A confirmed card does not prove a recording exists for a given time, and Recall cannot tell whether the app received a real image it sent.

**Ask Before Sharing** goes back to individual reviews and keeps the setup, even if the app has disconnected. **Turn Off Images** removes this setup and its choice, so using images again needs a new setup. A different signed launcher is blocked while a grant is active. Choose **Ask Before Sharing** before allowing another launcher. Session details and **End Session** are under **Setup and sessions**. Ending a session leaves the saved choice intact. The same controls apply to T3 Code and Claude Code with their own setups.

This command needs a build signed with an Apple certificate, so it doesn't work in RC4:

```sh
/Applications/Recall.app/Contents/MacOS/recall connect --client codex --visual
```

Use the signed app and a signed, hardened launcher. An unrecognized launcher, a missing capture record or a privacy rule can make the image unavailable. A request returns at most three recorded stills. Full access does not turn on recording or stream live video.

If an image is unavailable, check the connected session under **Settings → AI Apps on This Mac → Manage Codex and Claude Desktop…**. When Recall can explain why it found no eligible frame, the hint appears there only. Your agent gets the same reply whether the recording is missing or protected.

If you just copied a marked interval, saving the overlapping video segment can take a few seconds. Try the same interval again. The agent’s request still uses the times you give it. Turning on sampling later cannot make an older recording shareable.

With either video trial on, Recall can save encrypted lists of app identifiers, including background apps. An unidentified app with no visible windows is left out of the screen capture filter. A visible unidentified app, a hidden app in the filter, or a second display recorded within an hour can prevent sharing.

If the server fails to start, check that Recall is running with screen images enabled. Recall accepts four visual connections across all clients, and idle sessions can hold a connection. Close any you no longer need and start a fresh Codex session. Do the same after a screen lock closes the connection.

To disconnect, run the same command with `--revoke`. Recall revokes the registration first. If the launch command matches, Codex removes the entire `recall-visual` entry, including any custom tool permissions. To keep those settings, remove Codex in Recall’s Screen images section instead. If an entry remains, inspect `codex mcp get recall-visual` privately before using `codex mcp remove recall-visual`. The original `recall` connection is independent.

#### Manual setup

Claude Code:

```sh
claude mcp add --scope user recall -- /Applications/Recall.app/Contents/MacOS/recall mcp
```

`recall connect` runs that command for you, with the path of the `recall` you ran and your data folder. If Claude Code already has the same entry, it stays as it is. If it has a different one, Recall says what it runs and leaves it alone unless you add `--replace`. If a replacement fails, Recall tries to put the old entry back. If it can’t, it tells you where a copy is saved. With `--visual`, the `recall-visual` entry follows the same rules, but Recall updates its own entry without asking when only its registration ID is out of date. `--visual --revoke` always turns the image setup off, and removes the entry only if this Recall set it up. `recall connect` also adds the SessionStart hook described under `recall hook session-start` to `~/.claude/settings.json` (or `$CLAUDE_CONFIG_DIR/settings.json` when that is set), keeping your other settings and replacing an older Recall hook. With `--prompt-hook` it also adds the `recall hook prompt-submit` UserPromptSubmit hook; without it, it removes that hook if an earlier `recall connect --prompt-hook` added it. If Claude Code's `claude` is not on your PATH, it prints the command to paste instead, and adds no hook. Run it through the `recall` link install.sh made, or Recall.app's own copy, so Claude gets the signed one.

Claude Desktop: open Settings, then Developer, then Edit Config, and add this to `claude_desktop_config.json`. Restart Claude Desktop afterwards.

```json
{
  "mcpServers": {
    "recall": {
      "command": "/Applications/Recall.app/Contents/MacOS/recall",
      "args": ["mcp"]
    }
  }
}
```

Cursor: add the same `recall` entry to `~/.cursor/mcp.json`, or create that file with the JSON above. Save it and restart Cursor. If Recall is off in Cursor’s list of MCP servers, turn it on. Depending on its settings, Cursor may use Recall without asking you first. We haven’t tried this in Cursor itself yet. If its settings look different, see [Cursor’s own MCP guide](https://cursor.com/docs/context/mcp).

To check that it worked, ask the assistant something, then run `/Applications/Recall.app/Contents/MacOS/recall status --claude`. It names the assistant that last started `recall mcp`, when it connected and when it last called a tool, for example "Claude:        claude-code connected Dec 12, 2026 at 5:10 PM, last asked Dec 12, 2026 at 5:12 PM". Below that it prints today's receipt: how many times the assistant called each tool and how many bytes Recall sent back, for example "Claude asked 4 times today, about 1.2k tokens". The same line shows under **Settings… > AI Apps on This Mac > Connect to Claude Code…**. `recall mcp` keeps these values, and nothing else, in `claude-status.json` in the data folder: no text, titles or queries.

With a data folder other than the default, add `"env": {"RECALL_DATA_DIR": "/path/to/folder"}` next to `args`, or put `-e RECALL_DATA_DIR=/path/to/folder` before the `--` in the `claude mcp add` line.

If the menu bar server is on, Claude Code can also reach it over HTTP. This copies the token into Claude Code's settings, so run it again after `recall server rotate-token`:

```sh
claude mcp add --scope user --transport http recall-http http://127.0.0.1:3939/mcp \
  --header "Authorization: Bearer $(cat ~/Library/Application\ Support/Recall/server-token)"
```

## Search in Recall

Press Option-F to see recent moments. Type words you saw on screen or heard in a recording. Use **Search filters** to narrow results by time, source, app, or speaker. Select a result with the Up and Down arrows. Press Return to open it. The words you searched for are marked in its text. In a screen result, press Return again to go to them. Escape takes you back to the list. Press Escape there to close the panel.

Open a result to browse nearby frames or play the matching audio. Recent frames can take a few minutes to appear. Recall checks again while the result stays open. Some results have text only.

Sound from a recording starts muted. Before it plays, Recall lists the audio streams that are recording or whose state it cannot tell, says which would pause, and waits for you to choose **Play Sound**. While Recall plays sound, microphone recording pauses, so anything you say then is not recorded. System audio keeps recording, without Recall's own sound, only when Recall can leave that sound out. Otherwise system audio pauses too. A paused stream stays paused for about half a second after playback ends. If what playing would do changes while sound plays, playback stops and Recall asks again.

## Replay

Choose **Replay Last 30 Seconds** in the menu or press Option-Command-R in the search panel. Replay opens on the last 30 seconds. **Replay length** changes that to the last 5 minutes or the last hour.

Replay shows only what Recall has saved. Left alone, Recall saves a stretch of speech about 3 seconds after you stop talking, at a short pause once its chunk is 20 seconds long, or when the chunk reaches 30 seconds. It saves video in 5-minute files. So that the last moments get there sooner, opening Replay asks the recorders to start saving early:

- **Speech.** If a chunk of speech is open, Recall saves the part heard so far at the next short pause, once about one more second of audio has come in. It does this once for each time you open Replay, only if the pause and that one more second both come within about 5 seconds, only if that part is heard as speech, and not again within 10 seconds of audio. The rest of the chunk is saved when it would have been saved anyway. No audio is added, dropped or repeated. Only the point where one clip ends and the next begins moves.
- **Frames.** Recall saves the frames for the screen moments Replay shows without waiting for the 5-minute file to end, and asks again while Replay stays open.

Starting to save sooner is not the same as ready to play. Speech shows up in Replay, and can be played, only after its clip has been transcribed. That takes a few more seconds, and longer when earlier audio is still waiting its turn. Frames show up once they are saved. Audio with no transcript yet is never played. Replay checks again while it stays open.

Replay does not change what is recorded. What is excluded, paused or deleted stays out. While Recall is paused, opening Replay asks for nothing.

Pause works as it did before. It throws away what is still open or waiting, as "Pause" describes, and it does not delete a clip that is already being transcribed or frames that are already saved. Because Replay starts saving sooner, speech and frames from just before a pause may already be saved when you pause, where they would otherwise still have been in memory. **Delete Recent** and `recall delete` remove them like any other recording.

## Search page

If you prefer a browser, run `recall ui` with the local server on (see "Server and MCP"). You can also start a temporary server in Terminal.

```sh
recall ui              # open the page from the server in Recall.app
recall ui --serve      # run a server in this terminal and open the page; Control-C stops it
recall ui --no-open    # print the link instead of opening the browser
recall ui --at "2h ago"  # open that moment, with the time filter 30 minutes either side
```

`--at` takes the same times as `since` and `until`: ISO 8601 such as `2026-12-14T09:30:00Z`, a date, `2h ago`, a clock time such as `14:05` or `yesterday 10:00`, or Unix seconds. When you want to see a moment an AI app found, it's told to point you to **Search Recall…** in the menu, which needs no Terminal and no local server.

With the server off, `recall ui` starts nothing and prints how to turn it on.

The page has one search box and these filters:

- Mode: words and meaning, exact words, or meaning only. Meaning only is greyed out, with the reason, until a meaning model is downloaded.
- When: any time, the last hour, today, yesterday, the last 7 days, or a custom from and to.
- Kind (screen, audio or both), app, and speaker. The app and speaker lists hold what Recall has seen.

Before you search, the page shows where you left off, the last 5 places you worked in the past two hours, and the web searches Recall saw in the last day. Click a window to see the screen and what was said at that moment, or a search to search your history for it. A page opened with `--at` shows that moment straight away, beside up to 5 windows from the 30 minutes either side and when each was first seen in that time. Press `/` outside a text field or list to jump to the search box.

Results come grouped by day. Each shows the time, the app or speaker, the window title and page address when there is one, and a few words with the match marked. Use the up and down arrows to move between results and Enter to open one.

An open result shows:

- The screen at that moment, from the visual record, with Previous and Next buttons and a slider over the frames five minutes either side. Next to each frame is the screen text saved nearest it. Without a picture near that time, the page says so and shows the saved screen text. If the nearest picture shows a different moment, the page shows the text for the time you opened as well.
- What was said a minute either side, with speaker labels. For an audio result, its own line is highlighted.

Everything stays on this Mac. The page is plain HTML, CSS and JavaScript shipped inside Recall.app. It loads no fonts, scripts or anything else from the internet, and it only talks to the server on 127.0.0.1.

How the page gets the token: `recall ui` opens `http://127.0.0.1:3939/ui/#ticket=...`. The ticket works once, within two minutes. The page trades it for a read-only token that can search and look but cannot pause recording, keeps that token in that browser tab only and removes the ticket from the address bar. So your browser history, which a browser may sync to its cloud, only ever holds a used ticket. Closing the tab forgets the token. A bookmark or an old link says to run `recall ui`, and so does an open page after `recall server rotate-token` or a server restart.

How frames are shown: the server decrypts that 5-minute video file into a private temporary file, reads one frame and sends the picture. It keeps the decrypted file for up to 30 seconds after the last frame was read from it, so the next frame opens faster. Only the video read last is kept this way. When the recording is deleted, its decrypted file is removed too, usually within a fraction of a second. The browser is told not to cache pictures.

To try the page on made-up history, without your recordings or the Keychain:

```sh
RECALL_UI_DEMO_PORT=3940 swift test --filter serveASearchPageDemo
```

It prints a one-time link to open within two minutes, serves five moments, a short conversation and an 8-frame video for ten minutes, then deletes it all. Its keys live only in memory.

## Uninstall

### A downloaded copy

1. If you connected Claude Desktop or Codex in Recall's Settings, choose **Disconnect** there first. For Claude Code, Cursor or anything you added by hand, see "What stays behind". If you set up **Cloud AI Apps** in Settings, choose **Stop and Revoke** in that section. If you turned on Back Up Everything, turn it off in Settings and wait until it is off. That removes its copy from Google Drive. If you delete your history first, the copy stays there and Recall can't remove it any more. If **Keep old video and audio on Google Drive** is on, turn it off too and choose whether to delete the copies. A build without a Google client can't delete the older archive's copies.
2. Turn off **Open at Login** in Settings.
3. To delete your history too, choose **Open Data Folder** in Settings and leave that Finder window open.
4. Choose **Quit & Close AI Connections** in the Recall menu, or **Quit Recall** if no AI app is connected.
5. Move Recall from Applications to the Trash.

That keeps your history. To delete it, move the folder from step 3 to the Trash. It is usually `~/Library/Application Support/Recall`, or `~/Recall` for an older history. Then remove its keys in Terminal:

```sh
for key in database-key media-key google-refresh-token; do
  security delete-generic-password -s io.github.harsha0912.recall -a "$key"
done
```

These keys open every Recall history on this Mac, so only delete them if you want none of them. A key that was never made gives a "could not be found" message, which is fine. A Time Machine backup can hold both the history and its keys, so delete those backups too if you want everything gone.

### A copy built from source

```sh
scripts/uninstall.sh
```

If you turned on Back Up Everything, first turn it off in Settings and wait until it is off, as above.

It quits Recall, stops any `recall mcp` or `recall server` that an assistant started from the app, turns off Start at login, and removes Recall.app and the `recall` link. Then it asks whether to delete your history (the data folder) and Recall's Keychain keys. Anything but `yes` keeps them. `--delete-data` deletes them without asking, `--keep-data` keeps them without asking, and `--dry-run` prints every step and changes nothing. Use the same `--prefix` and `--bin-dir` you installed with.

Delete the keys together with the folder. A key without its folder is useless, and a folder without its keys can't be opened. A Time Machine backup can hold both.

### What stays behind

Both ways can leave these:

- A full backup on Google Drive, if you turned on **Back Up Everything** and didn't turn it off first, left the copy there, or restored this history from one. Copies of older video and audio, if you ever turned on **Keep old video and audio on Google Drive** and didn't delete them. To delete all of this yourself, see [Google Drive sign-in](#google-drive-sign-in-optional).
- The downloaded models. The speech models are in `~/Library/Application Support/FluidAudio/Models`, which other apps that use FluidAudio may share. The search models are in `~/Library/Application Support/Recall/models`, unless you deleted that folder.
- The assistant's setting, if you didn't disconnect it first. Remove it with `claude mcp remove recall` or `codex mcp remove recall`, or delete the `recall` entry in Claude Desktop's config or `~/.cursor/mcp.json`. If you set up screen images, remove `recall-visual` the same way. In `~/.claude/settings.json`, delete any hook whose command runs `recall` with `hook session-start` or `hook prompt-submit`.
- The permission switches. To clear them, run `tccutil reset All io.github.harsha0912.recall` yourself. That also clears the switches of any other Recall build on the Mac.

## Troubleshooting

- **A permission is on but Recall acts as if it is off.** Quit Recall from its menu and open it again. Screen Recording always needs this, and macOS offers a Quit & Reopen button for it.
- **The Keychain asks for your password after every build, or the switches stop working.** Check the signing warning in `scripts/install.sh`. An ad hoc signature changes when the build changes. Rebuild with a consistent certificate (see "Why the signing step matters"). You may need to turn each switch off and on again.
- **The welcome window does not come back.** Before Recall has saved anything, pause it with no end time and choose **Finish Setup…** in its menu. That isn’t there when Recall finds an older history or can’t tell whether there is one. Later, use **Settings → Permissions** to check access. To see the window again anyway: it remembers what you skipped in `onboarding.json` in the data folder. Delete that file and reopen Recall.

## How much disk

Measured on this Mac (M5 Max, 64 GB, heavy tier, 4112 x 2658 display). "A day" is 8 active hours. `recall status` shows your own numbers: the size of each store, the total against the budget, how fast each grew over the last 3 days, and about how many days are left.

| Store | Per active hour | Per day | Kept for | Steady state with default settings |
| --- | --- | --- | --- | --- |
| Screen text and its keyword index | 3.1 MB | 25 MB | 90 days | about 2.3 GB |
| Meaning search vectors | 2.2 MB | 18 MB | 90 days | about 1.6 GB |
| Video, busy screen | 155 MB | 1.2 GB | 14 days | 17 GB |
| Video, nearly idle screen | 4 MB | 32 MB | 14 days | 0.5 GB |
| Audio, per stream, while someone speaks | 4.5 MB | 9 MB for 2 hours of speech | 30 days | 0.3 GB for one stream, 0.5 GB for both |
| Anything, while idle or silent | 0 | 0 | | |

Where the numbers come from:

- Text and vectors: `StorageBenchTests.simulatedHourOfScreenText` (run it with `RECALL_STORAGE_BENCH=/path/out.json swift test --filter simulatedHourOfScreenText`), a made-up hour of a document being edited, a page being scrolled and a chat window, captured every 2 seconds, with 384-dimension vectors like bge-small. Before shared text blocks the same hour took 12.0 MB (7.6 MB text and index, 4.4 MB vectors). Real screens vary: a page you read once costs more than a window you keep editing.
- Video: `recall visual spike`, 10 minutes each (see "Visual record" below). That was at full resolution. Both tiers now record at half, so expect less video than the table shows.
- Audio: AAC at 24 kbps, about 25 KB per 20 seconds of saved audio. Only speech is saved, so the per-day number is your hours of talking, not your hours at the Mac.
- The light tier is not measured here. It keeps half the resolution and 7 days of video, so estimate a third of the video numbers until someone measures the 8 GB Air.

Recall writes nothing while there is nothing to record. With the same window on screen, screen text writes nothing to `recall.db` or its WAL (`anHourOfTheSameWindowWritesNothingAfterTheFirstCapture`), and the visual record keeps no frame and writes no file (`anHourOfAnUnchangedScreenKeepsOneFrameAndWritesNoFile`). With the mic on in a quiet room, no audio file, row or transcript is written (`tenMinutesOfAQuietRoomWriteNothingAndNeverAskTheSpeechCheck`, `silenceWritesNothingEvenWithoutTheLevelGate`), and a sound with no speech in it is checked by a small voice detector and dropped before it is written (`soundWithoutSpeechIsNeitherSavedNorTranscribed`). The only file that changes while idle is `app-status.json`, rewritten every 30 seconds so `recall status` knows the app is alive.

## Benchmarks

### Speech to text

Measured on an M5 Max with 64 GB, in 30 second chunks the way the app transcribes. Lower WER is better. "Wait" is the time from the end of a chunk to its text. The full tables, the method and every other engine are in [bench/results/RESULTS.md](bench/results/RESULTS.md) and [bench/README.md](bench/README.md).

| Engine | Meeting with crosstalk, WER | Clean speech, WER | Median wait | Peak memory |
| --- | --- | --- | --- | --- |
| FluidAudio Parakeet v2 (used by both tiers) | 17.8% | 3.6% | 0.18 s | 152 MB |
| FluidAudio Parakeet v3 | 18.5% | 3.9% | 0.20 s | 179 MB |
| whisper.cpp large-v3-turbo | 20.9% | 2.4% | 0.31 s | 2203 MB |
| WhisperKit large-v3-turbo | 21.0% | 1.8% | 1.32 s | 703 MB |

Speaker labels use FluidAudio's offline diarizer: 26.9% DER on the meeting, and it found 4 of 4 speakers.

The M2 Air has not been measured yet. Its pick is an estimate until someone runs the benchmark there (issue #17).

Measured through Recall itself on this Mac (M5 Max), 10-minute clips:

| Clip | Whole file | 30 s chunks |
| --- | --- | --- |
| Four-person meeting (AMI), word error | 16.4% | 17.8% |
| One reader (LibriSpeech), word error | 1.8% | 3.6% |
| Meeting, speakers found (4 real) | 4 | 4 |
| Meeting, time taken including model load | 5.0 s | 8.7 s |

### Visual record

Measured on an M5 Max (4112 x 2658 display) with `recall visual spike`, 10 minutes each, on 2026-11-29. Disk use depends almost entirely on how much the screen changes:

| Run | Frames kept | Disk per hour | Recorder CPU, average (peak 1 s) | Energy |
| --- | --- | --- | --- | --- |
| Heavy, real screen, busy | 442 of 603 | 155 MB | 2.1% of one core (9.0%) | 36 mW |
| Heavy, real screen, nearly idle | 2 of 611 | 4 MB | 1.6% (7.6%) | 57 mW |
| Light, real screen, busy | 293 of 304 | 49 MB | 1.4% (9.9%) | 19 mW |
| Light, real screen, light use | 21 of 307 | 5 MB | 1.1% (7.1%) | 38 mW |
| Heavy, synthetic typing and scrolling | 199 of 600 | 149 MB | 0.4% | not measured |
| Light, synthetic typing and scrolling | 149 of 300 | 69 MB | 0.1% | not measured |

These runs were measured when the heavy tier recorded at full resolution (1.0). Since December 12, 2026 both tiers record at 0.5, normal sharpness on a Retina screen, so expect heavy-tier video closer to the light-tier rows; set `resolutionScale` to 1.0 to get full resolution back. At full resolution, a busy 8-hour day is about 1.2 GB on the heavy tier (17 GB for 14 days) and 0.4 GB on the light tier (2.8 GB for 7 days). If every frame changes, as with a video playing full screen, the cap allows about 450 MB an hour on heavy and 140 MB on light. The light-tier numbers come from this Mac at half resolution; nobody has measured the 8 GB Air yet. CPU counts only the Recall process, not the work macOS itself does to capture the screen.

### CPU, memory, battery and disk

**Not measured yet:** the signed download on a small Mac, and what Recall does to battery life on any Mac. Most numbers here are from older versions, on December 12 and 13, 2026. They count only Recall's own process. macOS also works for Recall, for example to capture the screen, and that comes on top.

On macOS 27, macOS's own screen recorder can use far more of the processor while Recall records, most of all while you browse. On the one Mac we measured, it kept a full core busy for 4 to 5 minutes at a time.

Measured on the M2 Air. CPU is a 3-minute `sample` per row on build 60dd935, as a share of one core. Disk is a 40-minute span on 2aa0653, scaled to an hour. Idle means nobody used the Mac but the room was not silent, so speech detection and transcription ran. Capturing means opening 6 web pages in Chrome. The M5 Max is not measured yet. See issue #11.

| Machine | Tier | CPU while idle | CPU while capturing | Memory | Disk per hour |
| --- | --- | --- | --- | --- | --- |
| M2 Air, 8 GB | light | 6.4% average, 43.2% peak | 4.6% average, 11.8% peak | TBD | about 15 MB with video and audio |
| M5 Max, 64 GB | heavy | TBD | TBD | TBD | TBD |

### Compared with Screenpipe

Unless a row says otherwise, Recall's numbers were measured on an 8 GB M2 Air on December 12 and 13, 2026, with the build named where we have it. Screenpipe's come from [its README](https://github.com/screenpipe/screenpipe), read on December 13, 2026; they are its own estimates, not our measurements.

| | Recall | Screenpipe |
| --- | --- | --- |
| Answer "what have I been working on?" | 1 MCP call and 579 tokens on a scripted test day (build 60dd935) | Search tools over the raw capture history |
| 20-question benchmark of everyday questions | 18 of 20 right on 60dd935, one of them borderline. Both misses passed on a re-run (e83ec2d) after a fix and a test setup correction | Not published |
| Disk per 8-hour workday | About 110 MB with text, vectors, video and audio, projected from about 7 recorded hours on one test-heavy day. Text and vectors were about 1.2 MB an hour of that | Not published |
| CPU while idle | Recall's own process only, older version, without the microphone: About 1.3% of one core after PR 300 (4ec0299, down from about 2.3%). Still being cut toward 1%, and a run with the microphone on is pending | About 5 to 20% while capturing |
| Memory while idle | Older version: 27 to 45 MB, up to 295 MB right after speech (e83ec2d). On another Mac, with nobody using it for at least 10 minutes: 217 to 275 MB with 1.0.5, rising slowly over about 5 hours, and 237 to 427 MB with 1.0.3 and 1.0.4 | About 0.5 to 3 GB for capture |
| Telemetry | None | PostHog and Sentry on by default, can be turned off |
| Encryption at rest | Always: SQLCipher database and encrypted media files, keys in the Keychain | Optional |
| Password prompts and password managers | Never recorded: the macOS password prompt and 23 password-manager and 2FA bundle IDs (about 15 apps) are left out of text and video | Password filters and a PII model |
| Platforms | macOS only | macOS, Windows and Linux |
| License | MIT, free | Source-available commercial license, free and paid plans |

Screenpipe does more in some places: it runs on Windows and Linux, and it has a plugin system. Recall is built to give Claude a small, useful summary instead of the raw history:

- **Copy context.** In **Settings… > AI Apps on This Mac**, **Copy Context for Claude** copies a short note of your recent windows, searches and work sessions, ready to paste into any chat.
- **Call receipt.** `recall status --claude` and **Settings… > AI Apps on This Mac** show how many times Claude asked today and about how many tokens Recall sent back.
- **Research topics.** The context note lists up to 3 topics you searched for in the last 3 days.
- **Error lines.** `get_recent_errors` gives Claude the compiler errors, exceptions and error pages you just saw, one line each.
- **Project-scoped search.** Claude Code can limit `search` and `get_recent_activity` to windows about its own project folder.
- **Time away.** Time away from the Mac is not counted as time spent on a window.

## Sleep, lock and login

Recall stops before your Mac sleeps and starts again when it wakes. macOS waits for it: the video segment and audio clip in progress are encoded, encrypted and saved before the Mac sleeps, or after 20 seconds if something hangs. A recorder that takes more than 10 seconds to stop is left behind and named in `recall status` under "Still stopping"; the rest still start at wake.

While the screen is locked, the screensaver runs or another user has the screen, Recall records nothing: no screen text, no video, no audio. The meaning index stops too and gives back the memory its model used. A lock always wins over wake. If the Mac wakes to a locked screen, Recall waits for the unlock. If the Mac wakes without turning the display on, as Power Nap does, Recall records nothing until the display comes on.

When only the display sleeps and the screen is not locked, Recall stops screen text and video but keeps the microphone going, and system audio too if call mode is on. Manual Call Mode can continue with the display off. Automatic meeting audio requires an awake display. Lock the screen if you want everything to stop. While the screen is locked the audio recorder drops every sample it receives, so even a microphone that is slow to let go records nothing.

Every 5 seconds Recall also checks the session. A lock it finds there stops everything at once, even without a notice. Only an unlock notice, or a check that clearly reads unlocked, starts recording again. On current macOS the lock flag simply disappears when the screen is unlocked, so Recall learns what that means on your Mac first: once it has seen the flag set while macOS said the screen locked, a missing flag counts as unlocked and a missed unlock notice is caught within about 10 seconds. Until then, after a macOS update, or if a lock ever arrives without the flag, only the unlock notice counts, and a missed one leaves Recall stopped until the next unlock. `recall status` shows which it is as "Lock check: confirmed on this macOS build" or "Lock check: notices only". Waking from sleep without a lock starts recording at once.

Locking the screen or switching to another user turns call mode off, including a lock Recall found by checking rather than by a notice. Turn it on again after you come back. A pause you chose stays a pause through sleep and lock. A timed pause ends at the time you picked, even if the Mac was asleep then.

At login, Recall waits for the Keychain if it is not unlocked yet. If the first try fails, it tries up to 8 more times over about 2.5 minutes. Only the first try may show a Keychain dialog; the retries ask the Keychain not to. If you choose Deny, Recall does not ask again by itself. Quit Recall, open it again and choose **Always Allow**. If the screen or the microphone is not ready, those recorders retry on their own, and so does the local server if its port is taken.

`recall status` shows what happened last:

```
  Last transition: wake (system): handled at 08:14:03
  Subsystems: capture away (screen locked); video away (screen locked); audio away (screen locked); indexer away (screen locked)
  Away: screen locked
  Lock check: confirmed on this macOS build (25A100)
  Note: every source stopped and saved before sleep
  Start at login: enabled, app at /Applications/Recall.app
```

Each transition also writes one line to the unified log, subsystem `io.github.harsha0912.recall`, category `capture`:

```sh
log show --last 1h --predicate 'subsystem == "io.github.harsha0912.recall"'
```

`recall login-item status` says whether Start at login is on, which copy of Recall.app it is, and warns when the running app is a different copy. Running `enable` twice registers once.

Not proven yet: none of this has run through a real sleep, lid close, lock or login. The tests drive every transition and order with fakes, and `scripts/verify-sleep-cycle.sh` drives simulated ones against a real app. What a real cycle must still check is listed in DECISIONS.md.

## Known limits

- A restore from Back Up Everything doesn't carry the hold of the older setting **Keep old video and audio on Google Drive**. If that setting kept recordings and text past your limits, the new Mac deletes them at its next cleanup. To keep them, raise the limits on the old Mac before its last backup.
- AI apps get text from Recall, but no pictures of your screen yet. That comes with a later update.
- On macOS 15, Recall has only been tried on a virtual Mac with made-up data. Recording, search, saved pictures and a restart worked. Not tried there: turning permissions on in System Settings while Recall runs, updates, real calls and a real Mac.
- In languages written without spaces, such as Chinese, Japanese and Thai, searching for a word in the middle of a sentence may not find it.
- Apple Silicon only. Intel Macs are not supported.
- On the search page, screen text that itself contains `**` is highlighted in the wrong place, because the server marks matches with `**`.
- Every frame on the search page decrypts its whole 5-minute file, so the slider fetches a frame only once you stop dragging.
- The search page uses the browser's clock and time zone.
- Meaning search needs macOS 15 or newer. On macOS 14 search is keyword only.
- macOS itself asks every so often whether Recall may continue to record the screen and audio. That reminder comes from macOS, and Recall cannot prevent it.
- Private window detection reads window titles only, both the window list's and the one Accessibility reports. It catches "Private Browsing", "Incognito", "InPrivate" and the translated markers in `ExclusionDefaults.swift`. Chrome Incognito was checked on a real Mac. Edge 159 and Brave 159 were checked once each on a cloud Mac with macOS 26.6.2 and a generated page: nothing from their private windows was saved. Recall doesn't read their page text in normal windows either. Safari's own strings suggest it adds "Private Browsing" to the title, but Safari and Firefox private windows were not part of that check. Recall leaves windows of Firefox and the browsers built on it that it recognizes out of text and video anyway. In other browsers, a private window without one of those markers in either title is recorded. If you use one, add that browser's bundle ID to `excludedBundleIDs` in `config.json`.
- The video has no frames from the last 2 to 5 seconds before recording stops, pauses or the screen locks, because no check has passed them.
- Frames wait in memory until a check passes them. At the heavy tier's reduced scale that is about 45 MB. The hold never takes more than 256 MB; past that the oldest frames are dropped.
- If macOS refuses to apply a new video filter, Recall records no video until it does, retries after 0.5, 1, 2, 4 and 8 seconds and then every 15 seconds, and the status says "the screen filter could not be updated, retrying".
- Recall treats an app as a browser when its bundle ID is on its list, or its bundle holds a Chromium framework (a framework with `chrome_100_percent.pak`) or Gecko (`XUL`), or it registers to open http or https addresses. Electron and CEF apps (an `app.asar`, `Resources/app`, `Electron Framework` or `Chromium Embedded Framework` in the bundle) are not browsers, even when they register for http. A browser built on Electron, or a WebKit browser that is neither listed nor registered for http, is missed. Its windows are still left out of the video when their Accessibility title has a private marker. An app that registers for http without being a browser, such as a browser picker, has its windows left out of the video.
- Recall can treat a Gecko app as a browser by mistake. Use `neverBrowserBundleIDs` only for an app you know does not browse the web. It disables the address and site checks for that app. For the browsers built on Firefox that Recall knows by ID, it has no effect on text and video.
- An Electron browser can escape automatic browser detection. Add its bundle ID to `alwaysBrowserBundleIDs` so Recall can apply website exclusions. Fully exclude the app if Recall cannot check its pages reliably.
- A window of any app other than a browser stays out of the video until Recall has read its Accessibility title once, and after that until its window-list title changes. Frames are dropped for a moment when such a window opens or its title changes by more than a common spinner sign or a number. In common terminals, dots after a word and a sign such as `|` standing alone are fine too. An app that does not list its windows to Accessibility is left out of the video altogether, and the status names it, for example "a Notes window that could not be read". Without Accessibility permission this check is off and the window-list title alone decides.
- **A window title that keeps changing can cost pictures.** While a browser window's title changes all the time, such as a countdown on a page, Recall skips most pictures of the screen that window is on, and of your other screens too if it is the window in front. The same happens in other apps when the words in a title keep changing. Common spinner signs and changing numbers there usually cost no pictures. In common terminals such as Terminal, iTerm2 and Ghostty, neither do `|`, `/`, `-`, `\`, `+`, `!` and `.` standing alone or dots growing after a word. Less common signs such as arrows do, and so does any spinner in the window in front if you left its app out. In every app, some of the window's text can be missing, even when only a spinner moves. The microphone is still recorded, but a changing title in a browser can stop system sound, calls included.
- The video status says "no frames from macOS for N s" when a display is awake and the stream has sent nothing for 20 seconds. A screen that does not change can send few frames, so this is not always a fault, and Recall does not restart the stream for it.
- The Dock draws the thumbnail of a minimized window, and the Dock is recorded, so a minimized private window's thumbnail can reach the video.
- A browser window that opens, is captured and closes again within a few milliseconds, before the window list is read for that frame, can reach the video. Safari's picture in picture is drawn by a system process, not by Safari, so it is kept unless its title has a private marker.
- When a browser is in front and Recall cannot read the page address, it skips the page instead of saving it, because it cannot check the blocked sites. New tabs, settings pages, Vivaldi and Opera are skipped this way, and so may be other browsers we have not tested. Vivaldi 8.3 showed Recall neither the page nor its address. Opera 142 showed its address field, but not in a form Recall recognizes.
- A browser window that is not in front is read again when its title or frame changes, and otherwise in turn with the other windows, two a refresh, one refresh every 2 seconds. With six browser windows on screen each is read about every 6 seconds. If its page turns into a blocked site without changing the window title, the video keeps it until that turn comes. The window in front is still checked on every frame.
- Browser windows on another Space are left out of the video until you switch to them and the next refresh checks them. Frames are dropped for a moment whenever a browser window's title changes.
- Call mode can omit system sound when Recall detects a private, blocked or unreadable page. The setting for private windows and the ability to match playback to an app both affect this decision. A browser's own pages count as read and allowed for sound: a new tab, settings, history, DevTools, or any `chrome:`, `about:`, `edge:`, `brave:`, `vivaldi:`, `opera:`, `arc:` or `devtools:` address in the address bar, unless the window is private. They are still left out of the video and the text, and Recall still stores no address for them. A window with no address bar counts as read too when every page in it has one of those addresses, such as DevTools in its own window or the profile picker. The status line then says "silenced" and why: Accessibility is not granted, a private window or a blocked site in a named browser, or a browser window that could not be read. When more than one applies it names each, private windows first, for example "silenced: a private window in Google Chrome and a blocked site in Google Chrome". It never shows the window title or the address. If the check itself fails or takes more than 5 seconds, the status says "the privacy check failed" or "did not finish", and the audio is dropped. macOS reports playback by process. When one browser has both an allowed window and a blocked window, Recall cannot tell which one made the sound. It can drop the entire system mix while that browser may be playing.
- macOS may leave a window on another Space out of its Accessibility list. An unreadable or unmatched browser window can block recordings from other windows of that browser. Some windows have no readable title.
- With Call Mode or meeting notes on, a hidden browser window that Recall cannot read can stop system sound from being saved. With Safari or Firefox, that can be the sound of every app, calls included. In our tests, typing an address in Safari before a call was enough. A browser window whose title changes just while Recall reads it can count as unreadable too. In meeting notes, Recall then looks a second time, so it takes two such moments in a row to end a call's sound. In Call Mode, Chrome, Edge and Brave cause this only while they play sound. In meeting notes, they don't cause it for Teams, Webex or Zoom. In Call Mode, the menu then usually shows **System Audio Limited…**, and **Settings → Status** says a window "could not be read". In meeting notes, Teams and Webex show **Meeting Audio Stopped…**, while notes for Zoom carry on with only your microphone, and the menu says the call's sound stopped. Quit that browser completely and keep it closed while you need the sound, best before a call: once meeting notes lose a call's sound, it stays off until the next call. The microphone is still recorded. Google Meet notes use only your microphone from the start if your settings leave out private windows, so quitting a browser doesn't add their sound. If your settings include them, an unreadable window on screen can still stop that sound.
- With `"recordPrivateWindows": true`, a private label or unreadable offscreen window alone does not block system sound. You can hear a blocked site in a recording if it played from a window Recall could not check. Exclude the whole browser or pause recording before sensitive playback.
- When Recall can identify playback by a supported browser, it can restrict a privacy hold to the time that app may have played sound. An unidentifiable process or window can silence all system audio. New windows can lose the first words of allowed speech during these checks. A microphone may still pick up your speakers.
- A blocked site playing in a background tab is heard when the tab in front is allowed. Recall reads the address of the tab in front of each window only, and macOS gives sound per app, not per tab.
- During meeting notes, another app that uses the microphone can end the recording of the others.
- System audio is saved only around speech, like the microphone. In call mode, music, a game or a video with no talking is not saved at all, and a song under a call is kept only while someone talks over it. `recall audio record --keep-silence` keeps everything. The audio line in `recall status` counts what the speech check threw away ("N without speech not saved").
- Quiet speech can be missed. A 30 ms frame counts as speech when it is louder than -55 dBFS and at least 10 dB above the room's noise floor, which the detector follows as it changes. A chunk needs 0.15 s of such frames to be kept, and then Silero VAD must give at least 0.5 to one 256 ms window in it. A whisper, a speaker across the room or a call turned down low can fall under that and is not saved. Nobody has measured where that line falls on a real microphone yet.
- System audio is kept only after a privacy check that ran after it was heard, so it reaches transcripts 2 to 4 seconds late, and the last 2 to 4 seconds before call mode turns off, the screen locks or Recall quits are lost. An excluded app that starts and stops playing between two checks, 2 seconds apart, can still be kept. A new browser window is noticed the moment it opens, and the audio from then until the next check is dropped, but a page in an existing window that visits a blocked site and leaves it again between two checks is not.
- Pausing throws away audio from the last minute that is still waiting for transcription. Locking the screen, sleep and quitting save it instead.
- Sleep, wake, lock, unlock, lid close, fast user switching and login have not been through a real cycle. Only simulated transitions and unit tests prove them so far.
- If macOS ignores Recall's request to wait at sleep, or the stop takes longer than 20 seconds, the video segment in progress can be lost. It lives in memory until it is saved.
- The speech model stays in memory while the screen is locked. Only the meaning index model is released.
- If the local server's listener fails on its own while the Mac is awake, nothing reopens it until the next wake or restart.
- The redactor works on text. It catches common secrets (cards, API keys, private keys, passwords, tokens in URLs) but not every format, and it masks a little too much sometimes, such as a word after "password is".
- A secret visible on screen in an app that is not excluded ends up in the video. Text redaction cannot scrub pixels. Blurring text that Vision reads and the redactor flags cost 77 ms per frame in fast mode and 324 ms in accurate mode, which we did not adopt (DECISIONS.md). Add the app to `excludedBundleIDs`, or pause first.
- When a window's text keeps growing, for example a chat reply being written, Recall updates the last moment instead of saving a copy every 2 seconds. Only the latest version of that moment is kept.
- With visual recording on, Recall can use on-device OCR when Accessibility provides too little text. A static image may be missed. Check `recall status` for OCR activity.
- The video file in progress lives in memory, never on disk, so a crash loses up to about 5 minutes of video, or more if the screen hardly changed.
- When you connect or disconnect a display, the video of every display stops for a few seconds and then starts again with the new setup.
- **Without a display, Recall can't record the Mac's sound.** On a Mac with no screen connected, such as a Mac mini, that includes the other people on a call. The microphone can still be recorded, but after the Mac sleeps, Recall records nothing until a display is on.
- `recall delete` cannot be sure the app dropped what it holds in memory if the app does not answer within 3 seconds. "Delete recent history" says what to do then.
- **Recall gets slower as your history grows.** After three months of heavy use, which is as long as Recall keeps text by default, a search from an AI app usually took 4 to 6 seconds in our tests, and 2 to 3 seconds when it only asked about the past week. After opening, Recall took up to 12 seconds to say "Recording", but it was already saving the screen and the Mac's sound. With a full year of heavy use, which you only get with a longer limit, a search from an AI app took about 30 seconds. We tested with about 3,300 made-up screens a day on a cloud Mac with 10 GB of memory.
- Speaker names can change for up to 10 minutes after the words were said, when the slower offline pass labels the stretch again (heavy tier only), and they start over when the app restarts. "Speaker 2" today and "Speaker 2" tomorrow are not the same person.
- The light tier is meant for Macs like the 8 GB M2 Air, but only CPU, disk use, memory and answer quality were measured on one. The speech and video numbers come from an M5 Max. There, the offline speaker relabel pass peaked near 1.1 GB of memory, which is why the light tier turns it off. Those measurements are from older versions. The signed download hasn't been measured on a small Mac yet.
- The microphone inside the app is unverified. On the integration run the app reported the mic as recording once the permission showed as granted, but nobody checked a clip or its transcript. The same code path is tested with a recorded WAV file in place of the microphone.
- Recall removes deleted items from its database and its search. That isn't a secure erase, neither of the database file nor of the disk. Deleting recent history also tries to remove local database upgrade backups. Copies outside Recall's control: older copies of those pages that the SSD keeps until it reuses the blocks, APFS snapshots, and Time Machine backups of the data folder. Those copies are still encrypted, so reading them needs the database key from your Keychain. To keep deleted minutes out of backups, exclude the data folder from Time Machine.
- When a delete cannot finish scrubbing, for example because another program is reading the database, `recall delete` says the text is gone from search and the scrub will finish later, instead of "Deleted".
- Screen text that repeats is stored once, but the keyword index still holds every moment in full, so it is now the biggest part of the text store. Indexing the shared pieces instead would change which moments a search finds.
- The voice detector that drops audio without speech (Silero VAD, through FluidAudio) has been tried on test Macs with generated speech and noise, not in many real rooms or with many microphones. Its threshold is low on purpose, so it keeps more than it drops. If its model cannot load, or takes more than 5 seconds to, every chunk with sound is kept.
- A database made before delete started scrubbing freed pages held text deleted back then in its free pages. The first time the menu bar app starts with the fix, it runs a one-time `VACUUM` that rewrites the file without them, if the disk has at least twice the database's size free. SQLite builds the new copy in an encrypted temporary file instead of in memory, and deletes it when the rewrite ends. Saving and searching in the app wait until the rewrite is done. If it is stopped or runs out of disk space, nothing is lost and it starts again the next time the app starts. The same happens if another program keeps reading the database for more than about five minutes after the rewrite. A local upgrade backup made before that open still holds them until it expires after 7 days or a delete removes it.
- If another program has the database open for reading at the moment of a delete (for example `recall mcp`), the WAL cannot be emptied straight away. The old page copies stay in it until the next checkpoint, which SQLite runs on its own as writes continue.
- A delete rewrites the whole search index in small steps. On a Mac busy with other work, that took about 10 to 14 seconds with 44,000 made-up moments (255 MB). Saving can wait a few seconds while the rows are removed. The time grows with the size of your history.

## Contributing

See CONTRIBUTING.md. Before you pick up work, read docs/ROADMAP.md, which covers the goal, the milestones and the two rules every change is checked against.

## License

MIT. See LICENSE. The licenses of the software Recall includes are in `Recall.app/Contents/Resources/Licenses.txt`.
