# Resume gallery uploads from bookmarks, not copies

Gallery drops survive a quit, crash or restart, superseding ADR 0003's rule that they do not. Each dropped file is noted on disk with a security-scoped bookmark and the connection it was dropped for, and the note is removed once the server has confirmed the upload. Copies of the originals are still never kept: they would double the disk space of a large drop, and the server's checksum handling already makes sending an uncertain file again safe.

Only gallery drops use the queue. Watched folders, bulk import and the Photos library move record their own progress, and a device import reads from temporary files that do not outlive the app.

Quitting keeps the notes; Stop and Dismiss remove them, because both are the user's decision. A file that failed stays noted until dismissed, except when the answer cannot change (unsupported, or in the Immich trash). Files noted for another connection are reported and dropped, never redirected. When everything unfinished can resume, a log out, restart or shutdown is not held up by the quit question.
