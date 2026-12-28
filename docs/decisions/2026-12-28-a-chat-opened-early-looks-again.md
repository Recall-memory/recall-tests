# A chat opened early looks again

December 28, 2026

`recall mcp` looked for the history once, when it started. An AI app opened before Recall had recorded anything got "nothing recorded" until its next session, also after Recall had begun to record. For somebody new that can be the first few minutes.

Now, while there is no history, each question that needs one looks again: a tool call, a prompt or the context resource. Once a history is there, the session goes on as if it had started then: same sharing settings, same checks on every answer. It doesn't look again after that.

It still says that it can't read anything when it isn't sure:

- the database file is empty, or holds no moment, speech, recording or pin yet
- there are signs of a backup, a restore or a copy from before an upgrade
- the history is from an older Recall. The session doesn't upgrade it. A new session does, as before.
- the settings can't be read, or Recall is closing its AI connections
- the session isn't on Recall's list of AI connections. Without a data folder it can't be on it at the start, so it's added before the history is opened. **Quit & Close AI Connections** then closes it like any other.
- macOS refuses the key. The session doesn't ask for it again, so it needs a new session.

## Limits

- Somebody who turned on a backup or restored one before the first question still needs a new session.
- If another Recall process is setting up the history at that moment, the answer waits for it, usually up to 10 seconds.
- A look opens the history for a moment to see whether it holds anything. A restore that checks at that same moment can fail once and say that another Recall process is using the database. Nothing is lost, and a second try works.
