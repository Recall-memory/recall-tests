# Read the end of a clip again when it has sound but no words

FluidAudio reads a clip of more than 15 seconds in windows of 14.88 seconds that start every 12.88 seconds. The last window can be short. If it comes back without words, FluidAudio leaves it out without an error. It tries again only for other models than Recall's English one.

## What we chose

`WordsAtTheEnd` looks at the sound after the last word. If at least 0.15 seconds of it count as speech by the clip cutter's own rule, the last 14.8 seconds are read once more, by themselves. That fits in one window.

Words are only added after the last known word:

- The second read has to contain that word, at most half a second from where it was. Otherwise nothing is added. If the last known word is from before the second read begins, all its words count.
- A word that starts before the last known one ends is left out, so nothing is doubled.
- A word where the clip has no sound is left out.
- If the second read fails, the first one stays as it is.

A clip without any words is left as it was, and so is one of up to 15 seconds, because it was already read in one go.

## What it costs

One more window for a clip with sound after its last word. Sound that isn't speech, such as typing, can cause a second read too.

The saved sound and the length of clips stay the same.

## Where to look

- `Sources/RecallAudio/WordsAtTheEnd.swift`
- `Sources/RecallAudio/Engines/ParakeetEngine.swift`
