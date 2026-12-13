# Changelog

## 0.1.0 (2026-12-13)

First release. The Docker image `ghcr.io/wise-dream/linguastack:0.1.0` contains
`api` (with the web app), `worker` and `bot`.

- Import EPUB 2/3, PDF with a text layer, DOCX, HTML, Markdown, TXT and zipped
  documentation repositories (mdBook, MkDocs, `SUMMARY.md`).
- Translation with Ollama, any OpenAI-compatible API or Anthropic Claude, run in
  the background on a PostgreSQL lease queue: pause, resume, cancel, switch the
  model mid-book, glossary, style, cost estimate before the start.
- Every translated segment is checked: placeholders, inline code and links must
  survive. Failing segments are retried in smaller steps; the rest are flagged
  for review. Manual edits keep a history.
- Side-by-side reader with search and reading position; a shared library.
- Export to EPUB, DOCX, Markdown, HTML or TXT, as translation only or bilingual.
- Telegram notifications and `/status` with pause and resume.
- Accounts with per-user data isolation, an admin panel, rate limits,
  Prometheus metrics, and backups with a restore drill in CI.
- The interface is in Russian.

Fixed before the release: a translation task that crashed its worker every
time was reclaimed forever. It now fails after `max_attempts` crashes in a row
without saving a batch, and the owner gets a Telegram error notification.

Known limitations are listed in the README.
