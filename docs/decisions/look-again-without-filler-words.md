# Search looks again without filler words

An AI app's `search` often gets a whole question, such as "What did I just say about the login button?". The word search needs every word, also "what", "did" and "I", so it found nothing. Search by meaning doesn't know a new page or remark yet, and needs the model.

When the first look finds no word match and no close match by meaning, `search` now looks once more:

- It leaves out the words `ask` also leaves out: question words, "say", "page" and times such as "10 minutes ago". There is no new word list.
- One or two words that are left must all match. Of three or more, one may be missing. Among pages, and among speech, what has every word comes first. Words in quotes must always match, up to three quotes. "1.0.10" and "v1.0.10" count as the same.
- When one may be missing, the reply's `note` says: "Some results may lack one word of the question. Check that they are about the same thing." A question about the Supabase login error can bring a Cloudflare login error, and an AI app has to know that.
- It only happens when a question word or another small word, such as "what", "did" or "the", was left out. A search such as "harbor invoice" or "login page" behaves as before. Of a question with more than eight such words only the eight most telling ones are used, as in `ask`. The others don't count, not even as the missing word.
- App, speaker, time, sharing rules and masking stay the same. A time in the question isn't used as a limit.

Apart from the question itself, described below, a word match or a close match by meaning from the first look is never changed. If there were only weak matches by meaning and the second look finds something, its results replace them. Quick Search, the search page, `recall search`, phrase search and `mode: keyword` or `meaning` still work as before.

## When the question itself is in the history

A question typed into an AI app is on the screen, and a dictated one is in the speech. It has every word, so `search` found only the question and not its answer.

- When the search text is clearly a question, `search` first looks for pages and speech that have it word for word. Capitals, accents and punctuation don't matter.
- It looks for them once in the pages and once in the speech. If there are any, both looks leave them out, also when they match by meaning. As many as fit are added after the other results: the newest one, then the newest from another app, or from another window if there's no other app, then the newest of every other window, then the rest, newest first. Speech counts as an app of its own.
- With a limit of two or more, the newest one always stays in the list. From a limit of ten on, the second one does too. That place is for an older conversation that has the question and its answer.
- If neither look finds anything else, or only weak matches by meaning, the answer is the same as before.
- Clearly a question means that it starts like one, such as "what did", "which ticket was" or "is there", or that it ends with a question mark and also has a question word or starts with a verb such as "did". An exact sentence from a page, such as "Hostname is not configured under images", isn't one, so its page stays first. Neither is a request, such as "Can you send the harbor invoice to Dana by Friday?", unless it asks to find or tell something, as in "Can you tell me when the launch is?".
- `ask`, phrase search, `mode: keyword` or `meaning`, Quick Search, the search page and `recall search` don't do this.

Known limits:

- When meaning finds a close match among older things, there is no second look, so something from the last minute can still be missed until it's indexed.
- `ask` doesn't take "in the last 10 minutes" for a time, only "10 minutes ago". So "last", "10" and "minutes" stay in the search, and it finds nothing or something else with these words. `since` works.
- A page with the question that is saved while the search is running can still come before the answer.
- A page counts as the question itself only when it has the question word for word. If the AI app asks in other words than the chat, or the chat has only part of the question so far, that chat can still come before the answer. Only English questions are recognized, and without a question mark not all of them: "what time did Anna call" and "whats the status" aren't.
- An older conversation with the question and its answer, a help page with the question as its heading, or a dialog that asks it also counts as the question itself. When something else matches, it comes after that, even if the answer is on it, and in a full list it can be missing, for example when a newer page in another app has the question too. Before, it came first.
- When very many pages have the question, search by meaning can find less beside them.
- The time all this takes was measured with 100,000 pages, but without search by meaning.
- `ask` also leaves out "page", "window", "voice" and similar words, and "not" and "never". The reply doesn't say so. "What does the login page say?" can bring something about another login, and "what did I not finish" can bring something finished.
