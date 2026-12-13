# LinguaStack

Translate whole books with language models and read them side by side with the original.
Upload an EPUB, PDF, DOCX, HTML, Markdown, TXT file or a zipped documentation repository.
LinguaStack splits it into segments and translates them in the background with a local model
(Ollama) or a cloud API, checking every answer. You can review and edit the result, then
export it as a translated or bilingual book.

**Status:** version 0.1.0 ([changelog](CHANGELOG.md)), with a Docker image on GHCR. All seven
stages of the [specification](PROJECT) are implemented, and a beta instance runs on my own server.
The interface and the detailed operations guide are in Russian; this page is the English
overview.

## What it does

- **Import** EPUB 2/3, PDF with a text layer, DOCX, HTML, Markdown, TXT, and documentation
  repositories (mdBook, MkDocs, `SUMMARY.md`). Everything is turned into one canonical document
  model with stable block IDs.
- **Translate** with Ollama, any OpenAI-compatible API, or Anthropic Claude. You can pause,
  resume and cancel, switch the model mid-book, and supply a glossary and a style. A cost
  estimate is shown before you start.
- **Check** every translated segment: protected code, links and placeholders must survive
  unchanged. Failing segments are retried in smaller steps; the rest are flagged for review.
- **Read** the original and the translation side by side, with search, reading position and
  per-segment edit history.
- **Export** to EPUB, DOCX, Markdown, HTML or TXT, as translation only or bilingual.
- **Get notified** in Telegram when a chapter or the whole book is done.

## Engineering highlights

- **A job queue on PostgreSQL alone, with leases.** Workers claim tasks with
  `UPDATE … WHERE id = (SELECT … FOR UPDATE SKIP LOCKED)`, keep them alive with a heartbeat, and
  lose them when they stop. A crashed worker's task is picked up by another worker once its lease
  expires, and finished segments are never translated or billed twice. A task that keeps
  crashing workers before saving anything fails after `max_attempts` tries instead of looping.
  The same claim enforces a per-user limit and a rule that the shared local Ollama runs one book
  at a time. SIGTERM finishes the current batch and returns the task without spending a retry.
  There is a [write-up of this design](https://github.com/wise-dream/wise-dream/blob/main/notes/linguastack-postgres-job-queue.md).
  Code: [`queue/repository.go`](backend/internal/queue/repository.go),
  [`queue/worker.go`](backend/internal/queue/worker.go).
- **Model output that can be checked by a machine.** Code, links and formulas are replaced with
  numbered markers before translation, and segments travel in a numbered envelope. Each answer
  is validated: markers, inline code and links must match exactly. When validation fails, the
  segment goes down a ladder: retry the batch, then translate the segment alone with its
  neighbours as context, then keep the code visible but require it byte for byte, and finally
  mark the segment as failed while the book continues. The masking and envelope code is fuzzed.
  Code: [`translation/`](backend/internal/translation), [`cdm/masking.go`](backend/internal/cdm/masking.go).
- **PDF parsing in a sandbox.** PDFium is compiled to WebAssembly and run with wazero. That
  means no CGO, no file system access, and page, time and memory limits. ZIP imports are
  limited in entries, total size and compression ratio.
- **Security defaults.**
  - Passwords are hashed with argon2id, and users' API keys are stored with AES-256-GCM.
  - A user-supplied model URL is checked against SSRF at save time and on every connection.
  - Text goes to an external provider only with explicit consent, which is re-checked before
    every batch.
  - Logs redact secrets.
  - Another user's objects answer 404, and a test walks every protected route to check this.
- **Operations.** Prometheus metrics, request IDs, and a distroless non-root image. Backup and
  restore scripts are exercised by a CI job that restores into a throwaway stack and checks the
  data.

## Architecture

```mermaid
flowchart LR
    web["Web app<br/>(Vue 3)"] -- "REST + SSE" --> api["api<br/>import, books, translations,<br/>exports, admin"]
    tg["Telegram"] <-- "long polling" --> bot["bot"]
    api -- "project + task<br/>in one transaction" --> pg[("PostgreSQL<br/>documents, segments,<br/>3 lease queues")]
    worker["worker<br/>N goroutines per process"] -- "claim / heartbeat / finish" --> pg
    bot -- "claims notifications" --> pg
    worker --> llm["Ollama · OpenAI-compatible · Anthropic"]
    api --- files[("File storage<br/>originals, images, exports")]
    worker --- files
```

`api`, `worker` and `bot` are three commands built from one Go module (`backend/`). The web app
is served by `api`. The three queues are translation tasks, export jobs and the Telegram
outbox, and they share the same lease pattern.

## Quick start

Requirements: Docker with Compose. For local models you also need
[Ollama](https://ollama.com) on the host.

```sh
cp .env.example .env
sed -i "s|^LINGUASTACK_SECRET_KEY=.*|LINGUASTACK_SECRET_KEY=$(openssl rand -base64 32)|" .env
docker compose up -d --build
# Open http://127.0.0.1:8000, register, then make yourself an admin:
docker compose exec api /app/api -set-role you@example.com=admin
```

To run the released image instead of building it, add
`LINGUASTACK_IMAGE=ghcr.io/wise-dream/linguastack:0.1.0` to `.env` and run
`docker compose pull && docker compose up -d`.

`.env.example` keeps session cookies usable over plain HTTP for a local trial. Before exposing
the app behind a TLS reverse proxy, set `LINGUASTACK_DB_PASSWORD` and remove
`LINGUASTACK_SESSION_COOKIE_SECURE=false`.
Production settings are in the [operations guide (Russian)](docs/README.ru.md#развёртывание):
proxy, Ollama access from containers, scaling workers, Telegram, backups.

## Development and tests

```sh
docker compose up -d db                     # PostgreSQL 17 on 127.0.0.1:5434
cd backend && make test && make lint        # Go tests against the real database
cd frontend && npm ci && npm run lint && npm run typecheck && npm test
npm run e2e                                 # Playwright: real api + worker, fake model provider
```

The Go module pins its toolchain (`go1.27.2`); any Go ≥ 1.21 downloads it automatically.
Tests never call paid APIs. A built-in fake provider simulates model behaviour, including
dropped markers, refusals, rate limits and timeouts. Live model tests are opt-in.

Results from an audit run at commit `722f5d2` on 2026-12-10:

| Suite | Result |
|---|---|
| Go, `go test -race ./...` against PostgreSQL 17 | 843 passed, 5 opt-in live tests skipped, 0 data races |
| Go statement coverage | 80.7 % (queue 82 %, translation 93 %, importers 92 %) |
| Frontend unit tests (Vitest) | 219 passed |
| End-to-end (Playwright, 9 scenarios × desktop and 390 px) | 18 passed |
| `golangci-lint` | 0 issues |

[CI](.github/workflows/ci.yml) runs the same suites on every push. It also builds the image and
runs the backup-and-restore drill.

### Measured: recovery after a worker is killed

With the default lease of 2 minutes, a worker was killed with `kill -9` in the middle of a book
of 401 segments. A second worker took the task over **105–116 s later**. That is the lease time
that was left plus at most 1.2 s. In each run the book finished 401/401, and every segment was
saved exactly once. This was 3 runs on a shared 12-thread Xeon E-2276G (2026-12-10, commits
`722f5d2` and `2c01280`), using the built-in fake provider. It checks the mechanism; it is not
a performance benchmark. To reproduce:
[`scripts/bench-recovery.sh crash`](scripts/bench-recovery.sh). The same script also measures
graceful handoff (`term`) and queue overhead (`throughput`).

## Limitations

- **The UI and the detailed docs are in Russian.**
- **Crash recovery waits for the lease** (2 minutes by default). Pause, cancel and model changes
  take effect between batches, which can take minutes on a CPU-only model.
- **Export jobs have no attempt limit.** An export that crashes its worker every time is
  retried after each lease (the build timeout). Translation tasks do have this limit.
- **Usage can be counted twice in one rare case.** A worker that lost its lease can still save
  the batch it was working on. The text stays correct (the first write wins), but token and
  cost counters can count that batch twice.
- **Cost in USD** is computed for Anthropic only; other providers report tokens.
- **Provider rate limits** are handled reactively, by backing off on 429 and `Retry-After`.
- **Not checked:** that the output is in the target language, and that the glossary was
  followed.
- **One PostgreSQL instance.** Claims are serialised by an advisory lock. That is fine at this
  scale, but it has not been load-tested with many workers.

## Documentation

These documents are in Russian:

- [`docs/README.ru.md`](docs/README.ru.md): the full guide. It covers setup, deployment,
  Telegram, administration, metrics, backups and the HTTP API.
- [`PROJECT`](PROJECT): the specification.
- [`docs/spec/SPEC-ADDENDUM.md`](docs/spec/SPEC-ADDENDUM.md): decisions made during
  implementation, each dated.
- [`docs/superpowers/plans/`](docs/superpowers/plans/): the implementation plans, including
  deviations from them.

## How it was built

LinguaStack was built with an AI coding agent (Claude Code). The agent worked from the
specification and the dated task plans in this repository. Decisions made along the way,
including bugs found in smoke runs and how they were fixed, are recorded with dates in the
[spec addendum](docs/spec/SPEC-ADDENDUM.md). The agent's working rules are in
[`CLAUDE.md`](CLAUDE.md).

## License

[MIT](LICENSE).
