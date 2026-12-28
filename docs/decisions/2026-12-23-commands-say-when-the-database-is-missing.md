# Commands say when the database is missing

December 23, 2026

- **No database:** commands said "No recordings yet." whenever `recall.db` wasn't there, even with copies of the database from before an upgrade beside it. They now say "The main database is missing. Local backup files remain." If the folder can't be read, or holds traces of a restore, a backup or copies on Google Drive, they say "No Recall database found."
- **What to do then:** `recall server run` and the tools for AI apps no longer suggest opening Recall right away. If a restore may be running, they say to let it finish. Otherwise they say to copy the whole folder first, because Recall can start an empty database there.

An AI app's session that started before the first recording didn't get the history. Since December 28 [it looks again](2026-12-28-a-chat-opened-early-looks-again.md).

Sound and video left without any database copy don't change the sentence.

Tests: `MissingDatabaseTests.swift` and `MCPTests.swift`.
