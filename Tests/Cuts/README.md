# Interruptions: does Recall go on recording?

A test for throwaway cloud Macs only. It builds Recall from the public code with its own app ID, a made-up key and an empty data folder. A small app speaks made-up sentences and shows changing text. Meanwhile the test interrupts Recall on purpose and counts what's missing afterwards.

- `interrupt.py`: the test, its limits and the counting. Plans: `stop` (pause, quit and open, a killed app, a simulated lock), `mac` (a second screen recorder, a busy Mac, a full disk image, the display off), `service` (macOS's recorder and sound service restarted, only on GitHub's Macs)
- `stage.swift`: the small app that speaks and shows text
- `Saved.swift`: a command for the test build that lists what was saved
- `watch-recall.sh`, `watch-helper.swift`: note memory, freezes and crash reports
