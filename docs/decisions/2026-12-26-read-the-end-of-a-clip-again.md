# Read the end of a clip again when it has sound but no words

FluidAudio reads a clip of more than 15 seconds in overlapping windows. For Recall's English model they are 14.88 seconds long and start every 12.88 seconds, so the last one can be short. If a window comes back without words, FluidAudio leaves it out without an error. It tries again only with the multilingual model, whose windows are cut differently.

## What we chose

`WordsAtTheEnd` looks at the sound after the last word. If at least 0.15 seconds of it count as speech by the clip cutter's own rule, the last 14.8 seconds are read once more, by themselves. That fits in one window.

Words are only added after the last known word:

- The second read has to contain that word, at most half a second from where it was. Otherwise nothing is added. If the last known word is from before the second read begins, all its words count.
- If the second read has that word more than once there, the latest one counts. A quickly repeated word can then lack one repetition, but isn't written twice.
- A word that starts before the last known one ends is left out.
- A word where the clip has no sound is left out.
- The words to add need at least two tokens and an average confidence of 0.7. FluidAudio asks the same of its own second try, because noise read again can turn into words. Here they have to pass once with punctuation and once without it, so a sure full stop can't carry an unsure word. The bar is for all added words together, not for each one.
- If the second read fails, the first one stays as it is.

A clip without any words is left as it was, and so is one of up to 15 seconds, because it was already read in one go.

## What it costs

One more window for a clip with sound after its last word. Sound that isn't speech, such as typing, can cause a second read too.

The saved sound and the length of clips stay the same.

## Where to look

- `Sources/RecallAudio/WordsAtTheEnd.swift`
- `Sources/RecallAudio/Engines/ParakeetEngine.swift`
