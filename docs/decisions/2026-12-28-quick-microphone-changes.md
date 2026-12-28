# Up to two more microphone changes in a row restart after 1 second

When the microphone stops on its own, Recall waits 1 second before it opens it again. A second stop before 3 seconds of audio had arrived used to wait 10 seconds. In a run on a virtual Mac with macOS 26, two changes 2 seconds apart left Recall deaf for 10.6 seconds after the second one, and 46 of 96 spoken words were missing.

Now two such stops after the first also wait 1 second. From the next one on, the wait is 10, 20, 40 and then 60 seconds, as before. At least 3 seconds of audio, or 30 seconds of recording, start the count again.

## Boundaries

- Only for the microphone. The computer's sound backs off as before.
- A start that fails still waits 5 seconds or longer, and a change right after it gets no short wait.
- What is saved, pause, deletion and permissions do not change.

## Tradeoff

A microphone that stops each time it is opened is now opened two more times before the long waits begin.
