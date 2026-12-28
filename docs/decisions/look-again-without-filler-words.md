# Search looks again without filler words

An AI app's `search` often gets a whole question, such as "What did I just say about the login button?". The word search needs every word, also "what", "did" and "I", so it found nothing. Search by meaning doesn't know a new page or remark yet, and needs the model.

When the first look finds no word match and no close match by meaning, `search` now looks once more:

- It leaves out the words `ask` also leaves out: question words, "say", "page" and times such as "10 minutes ago". There is no new word list.
- One or two words that are left must all match. Of three or more, one may be missing. Words in quotes must always match, up to three quotes. "1.0.10" and "v1.0.10" count as the same.
- When one may be missing, the reply's `note` says: "Some results may lack one word of the question. Check that they are about the same thing." A question about the Supabase login error can bring a Cloudflare login error, and an AI app has to know that.
- It only happens when a word was left out. A search such as "harbor invoice" behaves as before. Of a very long question only the eight most telling words are used, as in `ask`.
- App, speaker, time, sharing rules and masking stay the same. A time in the question isn't used as a limit.

A word match or a close match by meaning from the first look is never changed. If there were only weak matches by meaning and the second look finds something, its results replace them. Quick Search, the search page, `recall search`, phrase search and `mode: keyword` or `meaning` still work as before.

When meaning finds a close match among older things, there is no second look, so something from the last minute can still be missed until it's indexed.
