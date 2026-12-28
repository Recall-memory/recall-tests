# Search looks again without filler words

An AI app's `search` often gets a whole question, such as "What did I just say about the login button?". The word search needs every word, also "what", "did" and "I", so it found nothing. Search by meaning doesn't know a new page or remark yet, and needs the model.

When the first look finds no word match and no close match by meaning, `search` now looks once more:

- It leaves out the words `ask` also leaves out: question words, "say", "page" and times such as "10 minutes ago". There is no new word list.
- One or two words that are left must all match. Of three or more, one may be missing. Among pages, and among speech, what has every word comes first. Words in quotes must always match, up to three quotes. "1.0.10" and "v1.0.10" count as the same.
- When one may be missing, the reply's `note` says: "Some results may lack one word of the question. Check that they are about the same thing." A question about the Supabase login error can bring a Cloudflare login error, and an AI app has to know that.
- It only happens when a question word or another small word, such as "what", "did" or "the", was left out. A search such as "harbor invoice" or "login page" behaves as before. Of a question with more than eight such words only the eight most telling ones are used, as in `ask`. The others don't count, not even as the missing word.
- App, speaker, time, sharing rules and masking stay the same. A time in the question isn't used as a limit.

A word match or a close match by meaning from the first look is never changed. If there were only weak matches by meaning and the second look finds something, its results replace them. Quick Search, the search page, `recall search`, phrase search and `mode: keyword` or `meaning` still work as before.

Known limits:

- When meaning finds a close match among older things, there is no second look, so something from the last minute can still be missed until it's indexed.
- `ask` doesn't take "in the last 10 minutes" for a time, only "10 minutes ago". So "last", "10" and "minutes" stay in the search, and it finds nothing or something else with these words. `since` works.
- When the question itself is on the screen, for example in the chat where it was typed, the first look can find only that. Then there is no second look.
- `ask` also leaves out "page", "window", "voice" and similar words, and "not" and "never". The reply doesn't say so. "What does the login page say?" can bring something about another login, and "what did I not finish" can bring something finished.
