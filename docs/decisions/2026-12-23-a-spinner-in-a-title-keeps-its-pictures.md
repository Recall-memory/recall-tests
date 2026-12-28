# A spinner in a title keeps its pictures

Recall keeps a picture only while each window's title is the one it last checked. A terminal that shows a spinner or a count in its title changes it many times a second, so nearly every picture was dropped while the menu said "Recording".

- For apps that aren't browsers, a title still counts as checked when only its spinner signs, digits or growing dots differ. `ChangingTitle` compares the rest exactly, capital letters included.
- Since December 28, `|`, `/`, `-`, `\`, `+`, `!` and `.` count as spinner signs too, but only when they stand alone, with a space, the start or the end of the title on each side. Dots count as growing dots only right after a letter and before a space or the end. So `a/b`, `a-b`, `Wow!`, `notes.txt` and `cd ..` keep their signs. `!` and `.` are there for a coding agent that waits for an answer and turns its title from `[ ! ]` to `[ . ]` and back every second. `cd .` and `cd` are now the same title. `a - b` and `a b` are now the same title on purpose, because a sign that turns can't be told from a dash that stays.
- A title that is only such a sign away from one of your private window words gets no exception for these signs and dots, so it needs a new check. Titles that counted as the same before still do.
- Signs never include letters, digits, brackets or parentheses.
- The same rule applies when a picture arrives, when a requested picture comes back, and when the front window is checked again before saving.
- The window must still be the same one. The front window's process must match too, and for a requested picture also each window's process, place, layer and order.
- The whole title on screen is still searched for private window words at each picture. A title of only signs and a window that was never checked get no exception. Neither does a window in front whose app Recall can't identify.
- Browsers keep the exact rule, because their titles stand for the page whose address was checked. A page that counts down in its title still costs pictures.
- Text isn't helped. Text from pictures still needs the exact title, and a page of text is skipped when the title moves during both tries to read it.
- An app that is left out of recording gets no exception. In front, its spinner still costs pictures.
- If the app doesn't answer Accessibility in time, or its window is being moved while the title spins, the window is left out until the next check that works, about 2 seconds later. A steady title would have kept its last answer. That stays, because an old answer for a new title is a weaker check.
- Some signs aren't known, such as arrows and moons. A title that names a new program each time still costs pictures.

Rejected: ignoring titles of ordinary apps after the first check. A window can show something else under a new title, and the check has to see that.

In the real app with Terminal on a cloud Mac, a spinner kept 58 of 60 pictures and a steady title 59 of 60. A title that turns through `|`, `/`, `-` and `+` and one with growing dots kept none before December 28. The new signs haven't been tried there yet. `ChangingTitleTests` runs 30 made-up seconds with a title that changes ten times a second.
