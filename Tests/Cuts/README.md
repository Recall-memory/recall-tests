# Interruptions: does Recall go on recording?

A test for throwaway cloud Macs only. It builds Recall from the public code with its own app ID, a made-up key and an empty data folder. A small app speaks made-up sentences and shows changing text. Meanwhile the test interrupts Recall on purpose and counts what's missing afterwards.

**The question here:** does sound stay off after a pause that comes while the speech model still loads, and is it the same in 1.0.5? Each Mac builds and tests both versions in turn, one Mac starts with 1.0.10's code, the other with 1.0.5's. Each version has its own app ID and data folder.

**Limits, written before the first run:** the gap is real when, in a run that counts, the first new sentence saved after a pause starts later than 15 s after resuming, or never, while the status says it's recording. Four pauses in each version, all soon after a start: 35, 8, 35 and 3 s. "Same in 1.0.5" needs the gap in 1.0.5 too. Without a last line there's no result.

- `interrupt.py`: the test and the counting, plan `loading`
- `stage.swift`: the small app that speaks and shows text
- `Saved.swift`: a command for the test build that lists what was saved
- `watch-recall.sh`, `watch-helper.swift`: note memory, freezes and crash reports
