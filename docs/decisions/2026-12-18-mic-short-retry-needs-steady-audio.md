# Mic restarts after a device change need 3 seconds of steady audio for the short wait

When the microphone stops on its own, for example because the audio device changed, the recorder waits before it starts again. The first wait is 1 second. Each stop after that doubles the wait, starting at 10 seconds and stopping at 60 seconds. Before this change, the count went back to zero only after 30 seconds of steady recording. Switching between headsets twice within 30 seconds therefore left a 10 second hole.

## How the wait works

The recorder counts the audio each run actually takes in. It counts samples after the away check, the preview gate, the delete cutoff and the off window. Gap markers, away time, audio left out by the preview gate and audio heard before a delete count as zero. When the device stops, the recorder turns the count into seconds. That is the length of the audio itself, not time on a clock.

- At least `steadyAudio` seconds of audio, 3 by default: the failure count drops to 1, so the next start waits `afterInterruption`, 1 second.
- Less than that, including a single short batch, only gaps or no audio: the count goes up by one, and the wait keeps doubling as before.
- A start that throws still doubles the wait.
- The 30 second rule still applies. During a run, once a piece arrives more than 30 seconds after the run started, the count drops to zero. Its existing tests are unchanged.

**Changed on December 28, 2026:** the first two stops that follow within 3 seconds of audio also get the 1 second wait. See [two quick microphone changes](2026-12-28-quick-microphone-changes.md).

## Why 3 seconds

A device that flaps when the mic opens usually delivers a callback or two, about 100 ms each, before it posts a change. A real switch, such as putting on a headset during a call, delivers continuous audio for longer than that. 3 seconds is 30 typical batches. That is well above a flapping device's output and still much shorter than the 30 second rule. Before a flapping device that delivers 3 seconds of audio per run can restart, it has to wait those 3 seconds plus a 1 second wait. That caps it at about one restart every 4 seconds. A device that delivers less keeps backing off to 60 seconds.

This faster recovery is limited to the microphone. A system audio stream that stops repeatedly still backs off even if it delivers a few seconds of sound on each attempt. This limits requests to the shared screen capture service.

## Boundaries

Permission handling, discards, pause, away and what is saved do not change. Only the time before the next start changes. A short chunk is still saved when the device stops.

## Tradeoffs

A real switch that happens less than 3 seconds into a run still gets the longer wait. Counting audio rather than clock time means a device that sends buffered audio in a burst could reach 3 seconds faster than it really ran. The sample rate is fixed at 16 kHz, which keeps that small. None of this was checked on hardware.
