# Gaps in video and text

Runs the real Recall app on a throwaway cloud Mac with made-up data and looks for seconds without a saved picture and for words that were on screen but can't be found.

`start.sh COMMIT WORK_FOLDER PLAN`, inside a checkout of Recall, with `RECALL_CLOUD_JOB=1`, on a virtual Mac. Anywhere else it stops at once, because it moves the pointer and force-quits Safari, Chrome, Terminal and TextEdit.

1. Builds `Recall.app` from the checkout, with its own test ID, data folder, Keychain service and port.
2. Opens a small clock window that changes every second, then TextEdit, Terminal and Safari or Chrome with a page from a server on the same Mac.
3. Presses "Start recording" in Recall, moves the pointer, types and switches windows for up to 20 minutes.
4. Asks Recall's own local server for the times of the saved pictures and for the words, prints the numbers, and quits everything it opened.

It uses no account, sends nothing anywhere and changes nothing in the repository.

- `gaps.py`: the test and its plans
- `hands.swift`: pointer, keys, clock and extra windows
- `display.m`: a made-up second monitor
- `watch-recall.sh`, `watch-helper.swift`: memory, freezes and crash reports of the test app

`run-title-tests.sh` runs the title tests as written and with one rule taken out at a time. It expects `$OUT` (an empty folder) and `$RUN` (1).
