# Interruptions: does Recall go on recording?

A test for throwaway cloud Macs only. It builds Recall from the public code with its own app ID, a made-up key and an empty data folder. A small app speaks made-up sentences and shows changing text. Meanwhile the test interrupts Recall on purpose and counts what's missing afterwards.

**The question here:** is a page that was shown only during a pause or a lock missing from every saved text, as it should be? One Mac, 1.0.10's code.

**Limits, written before the first run:** a silence is checked when at least two pages were shown entirely inside it, from 3 s after it began to 1 s before it ended. Otherwise it's listed as not checked. Without a last line there's no result.

- `interrupt.py`: the test and the counting, plan `stop`
- `stage.swift`: the small app that speaks and shows text
- `Saved.swift`: a command for the test build that lists what was saved
- `watch-recall.sh`, `watch-helper.swift`: note memory, freezes and crash reports
