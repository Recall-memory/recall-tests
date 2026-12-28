# Windows someone asked for come to the front

Since macOS 14, `NSApp.activate()` is a request that macOS can turn down while another app is
active. In a test on macOS 26.6.2, Settings opened from the menu, with the item chosen through
Accessibility, was on top and had the keyboard, but the other app stayed active. macOS then drew the
whole sidebar gray until the first click.

The same steps on the same Mac were repeated with two other calls. `NSRunningApplication.activate`
left the other app active too. `activate(ignoringOtherApps: true)` made Recall active every time, with
the sidebar in its normal colors.

`AskedWindow.show` uses `activate(ignoringOtherApps: true)`. It is for what directly follows a
person's choice: search and Settings, AI Apps, reopening Recall while the welcome
window is up, and the questions and answers behind a menu choice or shortcut.

What can appear later or by itself keeps the polite `NSApp.activate()`: the welcome window at launch,
the cleanup page after a failed quit, an AI app's request to share screen images, a local server that
failed to start or save its setting, the result of hiding an app when its history had to be checked
first, and the note about opening Recall from Applications.

Once Recall is really active, macOS keeps it active after its last window closes. So
`AskedWindow.asking` remembers which app was in front, and goes back to it when the question closes.
If the person looked at another app in between, it goes back to that one. It stays in Recall if they
asked from inside Recall, or if a Recall window opened meanwhile. The search panel already did this
for itself.

The result of Delete Recent comes a moment after the question. If the person is still in the app they
asked from, or Recall itself is in front, it comes to the front like the question did. Then it gives
back the app they asked from, unless a Recall window opened meanwhile. If they moved to another app,
it keeps the polite call, and gives that app back.

A deletion that failed, may have left something behind or still has to scrub the database file
always keeps the polite call. The person may already be typing in their app again, and a Return
meant for that app could close the message before they read it. The same goes for the question to
try again, where Return means no and Recall forgets the chosen time. macOS can still grant the
polite call, so this lowers that chance and doesn't rule it out. Closing any of them gives back the
app in front when it opened. A queued removal of copies on Google Drive counts as clean, because it
follows by itself.

If Recall's history can't be reached after Try Again, or the Mac is locked by then, the message stays
as it was before: polite, with nothing given back.

**Setup comes back after a permission.** After macOS's microphone question Finder covered the setup
window, and after the Accessibility switch System Settings did. People had to look for it. When a
permission arrives that someone asked for in setup, or they say no to the microphone question, the
window goes on top again, without making Recall the active app. It does so at once and, unless
System Settings is in front by then, twice more within about a second, because macOS can put Finder in
front just after the answer. While a question from macOS is still open, it waits. After about 10
seconds it gives up. If another question opens during that second, the window stops there and stays
behind it. Without System Settings running, Recall sees only questions like the one for the
microphone. The window stays back if an app other than Finder,
System Settings or macOS's own questions is in front, or if another Recall window has the keyboard. It
stops as soon as someone presses another **Allow…**, or opens System Settings after the window has come
forward once. It does nothing at login, when a permission only flickers, or for one that nobody asked
for in setup. If macOS goes back to another app by itself after
the question, the window stays behind too: Recall can't tell that from someone who went there. Screen
recording is left out, because macOS then asks to **Quit & Reopen**, and that brings setup back as
before.

In the one run we watched on macOS 27.3.1, Accessibility already counted as allowed while someone was
still picking single apps in System Settings, before the first app was in the list. So after the
Accessibility switch, the window comes forward only once macOS says that Recall may read every app.
With only some apps, or without a clear answer, it stays back, because the next step is in System
Settings. The microphone question still brings it forward. Older versions can't answer that, so there
the switch is enough.

**The last page comes back too.** After **Start recording**, macOS asks whether Recall may record
without its window picker. In our tests on macOS 15, 26 and 27, Finder then covered the last page, the
one that says how to search. macOS doesn't tell Recall about that question, so for about 30 seconds
Recall looks for its window four times a second. Time with a question open doesn't count. When a
question is gone, the page goes on top like setup does. If the next question opens meanwhile, the page
waits for that one too. There is one more difference: it stays back while
System Settings is the app in front, because the question itself has a button that opens it. So the
page also stays back if Settings was still open and macOS goes back to it after **Allow**. Recall stops
looking when the page is closed or hidden, or after about 10 minutes with one question open. Other
questions from macOS can come from the same process, and Recall can't tell them apart. The page comes
back after those too.

The meeting notes window still uses the polite call. It's being redesigned, and coming to the front
would need the same way back when it closes.
