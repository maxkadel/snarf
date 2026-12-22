# Derivatives Service - Project Requirements

## Overview
Build a service that generates derivatives for Samvera repositories (Hyku and Hyrax): thumbnails, access copies of audio and video, extracted text and OCR. It writes them to object storage and tells the repository where they are. It replaces Hyrax's derivative jobs one repository at a time, beside the existing system, rather than replacing Hyrax.

**Every uploaded file is hostile until proven otherwise.** Many institutional repositories let any student at a university deposit, and derivative tools are large parsers fed whatever was uploaded. That assumption shapes the design more than speed does (see Threat model).

### Why derivatives first
Profiling Bulkrax imports on a Hyku staging deployment (December 2026):
- **Largest cost with files:** a work with one 9 MB JPEG took 27.8 job-seconds, against 6.9 for the same work without a file. Derivatives were 12.1 s of it.
- **Unreliable:** 4 of 50 derivative jobs failed on the first attempt, from a temp-file race in hydra-derivatives that is fixed upstream but unreleased.
- **Starves interactive work:** all jobs share one queue, so a staff upload made during a 2,000-work import waited a median 12.7 minutes, and up to 37, for its thumbnail (5 s when idle).
- **Storage cost:** derivatives and the image tile cache sit on network file storage (EFS), billed at roughly ten times object storage, and some derivative writers bypass Hyrax's storage adapter.
- **Clean boundary:** a derivative depends only on one original file and a recipe. Hyrax already looks derivatives up as file metadata by use (`thumbnail_file` and so on), so the service can take over generation without changing display.

The upstream gems (`hydra-derivatives`, `hydra-file_characterization`) get little maintenance, so improving them in place has no reviewers to lean on.

### What this is not for
Faster image thumbnails alone don't justify a service. Setting `IMAGE_PROCESSOR=libvips` in Hyku cut the derivative job from 12.1 s to 4.2 s per 9 MB JPEG, with no failed first attempts (50 works, one run each), and about 2.9 s of what's left is Hyrax saving and reindexing. Repositories should make that change now. The service has to earn its place on isolation, on keeping uploads ahead of bulk work, and on object storage.

### Prior art
[derivative_rodeo](https://github.com/notch8/derivative_rodeo) (2023) and its AWS Lambda companion SpaceStone made thumbnails, OCR and page images ahead of an import. Ideas worth keeping: recipes that know nothing about Rails or Hyrax, skipping outputs that already exist, and the hOCR, ALTO and word-coordinate formats IIIF Print expects. Snarf is a new codebase, not a fork.

### Before building
- **Sandbox spike:** prove the isolation below on the target Kubernetes clusters, and measure what it adds per tool run. The rest of the design depends on it.
- **Profile the other types:** time each step (download, tool, upload) for PDFs, audio and video. Only images have been measured.

---

## Threat model

**Assume:** anyone with a university login can upload. The bytes, filename, claimed MIME type and embedded metadata are all chosen by an attacker. The repository's own API client is trusted to say which tenant and file a request is for, and nothing more.

**Protect:** other tenants' files, storage and database credentials, the cluster's network, capacity for everyone else, and the people who open the derivatives.

| Threat | Requirement |
|---|---|
| A crafted file takes over a parser | Tools run in a **sandbox**: one short-lived process or container per tool run, non-root, read-only filesystem, no network, no credentials, and only that job's directory. A takeover yields one file the attacker already had. |
| A filename becomes a command, path or option | The service never receives the original filename. Inside a job the original is always `input`; storage keys use ids the repository assigns, checked against a strict pattern. Tools are run with argument arrays, never a shell. |
| A file lies about its type | Type comes from the content, never the name or the claimed MIME type. Each recipe has an allowlist and names the one loader it uses; a mismatch fails as `unsupported`. |
| A small file expands enormously | Before decoding, check the header against limits: bytes, pixels, pages, frames, duration. During the run, cap CPU time, wall time, memory, processes, disk and output size. |
| A file makes a tool fetch something | No network in the sandbox. Also ffmpeg with `-protocol_whitelist` and a demuxer allowlist (playlists can name other files and URLs); LibreOffice with macros and linked content off and a new profile per run. |
| A derivative attacks its viewer | Only re-encoded output is stored, and its type is checked first. No HTML or SVG outputs. hOCR and extracted text are data to be escaped, never markup to be trusted. |
| A derivative leaks something | Metadata such as GPS location is stripped from image and video outputs (colour profiles stay). Derivatives inherit the original's access rules, so the service never issues public URLs. |
| One account floods the queue | Limits per tenant and per submitter, using an opaque submitter id from the repository. A submitter over the limit drops to the bulk queue. |

**Two halves of a worker.** The *runner* holds credentials: it downloads the original, starts the sandbox, checks the outputs and uploads them. It never parses a file beyond bounded type detection. The *sandbox* parses files and holds nothing. Header checks that need a real parser also run in the sandbox.

**Sandbox options for the spike:** a pod per job under gVisor with a deny-all NetworkPolicy (strongest, slowest to start); bubblewrap or nsjail inside the worker pod (fast, but needs user namespaces that the cluster may not allow); a warm pool of sandbox containers that take one job each.

**Not covered:** the service is not a malware scanner. A clean thumbnail says nothing about whether the original is safe to download; the repository still decides that.

---

## Language & Runtime

**Ruby, without Rails.** Expected maintainers are Samvera community developers. The heavy work runs in external tools (libvips, ImageMagick, ffmpeg, Tesseract, Poppler), which run outside Ruby's global VM lock, so a worker can usefully run a few threads per process.

### Stack
| Concern | Choice |
|---|---|
| Runtime | Current stable MRI Ruby, YJIT enabled |
| HTTP API | Roda on Puma (cluster mode); thin layer over plain-Ruby core |
| Code loading | Zeitwerk over `lib/snarf/` (gem-style: file path = constant path) |
| Developer tooling | `bin/web`, `bin/worker`, `bin/console` (IRB with app loaded); Rake for migrations (`db:migrate`, `db:new_migration`) and operational tasks |
| Database | Sequel + `sequel_pg`; Sequel migrations; `insert_conflict` for idempotent writes |
| Background jobs | Sidekiq on Valkey 9 (BSD-licensed Redis fork; avoids Redis 8's licensing; Sidekiq needs 7.2 or later); enqueued through a thin `Snarf::Jobs.enqueue` wrapper so the backend is swappable |
| Sandbox | To be chosen by the spike (see Threat model). Every tool below runs inside it |
| Images | libvips' `vipsthumbnail`, so JPEGs shrink while they load (see Tool choices). Not `ruby-vips` in process: that would parse uploads next to the worker's credentials |
| JPEG 2000 | libvips with OpenJPEG, as its own recipe with only that loader allowed |
| PDF pages | libvips `pdfload` (PDFium, else Poppler) for page images, as its own recipe; Poppler `pdftotext` for text |
| Audio / video | `ffmpeg` / `ffprobe` subprocesses |
| OCR | Tesseract (hOCR and plain text) |
| Office documents | LibreOffice headless to PDF, then the PDF path |
| Subprocesses | One wrapper for every tool: starts the sandbox, argument arrays (never a shell string), timeout, kills the whole process group, captures bounded stderr, records a span |
| API param validation | `dry-validation` |
| API contract / docs | Hand-written `openapi.yaml` (spec-first; target OpenAPI 3.0 unless `committee` 3.1 support is confirmed); `committee` middleware for request validation and RSpec response conformance; Swagger UI or Redoc served statically at `/docs` |
| HTTP client | Faraday (callbacks to the repository) |
| Storage | `aws-sdk-s3` (S3/MinIO, multipart, streaming); local filesystem for tests and repositories still on EFS |
| Auth / rate limiting | `jwt`; `rack-attack` |
| Logging / metrics | `semantic_logger` (JSON); `prometheus-client`; OpenTelemetry, with a span per tool run |
| Testing | RSpec, WebMock, FactoryBot; real Postgres and MinIO via docker compose; a corpus of sample files per format, including broken ones |
| Linting / static analysis | RuboCop (style, lint, `Security/*` cops) with rubocop-rspec, rubocop-sequel and rubocop-rake; Reek (code smells) |
| Security scanning | CodeQL; Semgrep (Ruby rulesets + project rules for shell interpolation in subprocess calls, path traversal in storage keys, SSRF in callback URLs, Sequel SQL interpolation); bundler-audit + Dependabot (weekly version PRs and security updates) |

### Tool choices
Hyku today makes image thumbnails with ImageMagick (hydra-derivatives' default), extracts PDF text through Solr, and uses ImageMagick, Ghostscript, OpenJPEG and Tesseract for IIIF Print's page images and OCR. Its IIIF image server (riiif) already uses libvips.

**libvips over ImageMagick for images.** A 200×150 thumbnail, as Hyrax makes it, on a laptop (libvips 8.19, ImageMagick 7.1.2 Q16-HDRI), median of 5 runs:

| Original | ImageMagick as Hyrax calls it | ImageMagick with a JPEG size hint | libvips `thumbnail` |
|---|---:|---:|---:|
| 2000×1400 JPEG, 1 MB | 0.16 s, 116 MB | 0.04 s, 12 MB | 0.14 s, 28 MB |
| 6000×4200 JPEG, 4 MB | 1.31 s, 979 MB | 0.10 s, 21 MB | 0.19 s, 34 MB |
| 8000×5600 TIFF, 128 MB | 2.40 s, 1,731 MB | 2.13 s, 1,739 MB | 0.18 s, 67 MB |

- **Memory is the bigger difference.** ImageMagick decodes the whole image into memory before resizing. With 5 jobs on a worker, five TIFF masters need about 9 GB, so ImageMagick workers must be sized for the largest file. libvips streams, and its memory barely grows with image size.
- **ImageMagick can be fast on JPEGs.** With a `jpeg:size` hint it shrinks while decoding, and it beat libvips on JPEGs here. It can't do that for TIFF, the usual archival master.
- **Isolation has a cost.** About 0.13 s of each libvips time is process startup. `ruby-vips` in a long-running worker would avoid it, but we pay it to keep parsing away from credentials. The sandbox adds more; the spike measures how much.
- **libvips' own benchmark** (resize and sharpen a 10,000×10,000 TIFF) has it about 8× faster than ImageMagick with a sixteenth of the memory. The page notes its file-heavy test flatters libvips.

**Not ImageMagick in the worker image.** libvips loads JPEG, TIFF, PNG, WebP, HEIC/AVIF (through libheif), JPEG 2000, PDF and more without it. A format only ImageMagick reads (DICOM, for example) goes to a separate worker under a restrictive `policy.xml`, so ImageMagick's attack surface stays out of the main path.

**`VIPS_BLOCK_UNTRUSTED` by default.** libvips marks the loaders it doesn't consider safe for untrusted files. Checked on 8.19: with the flag set, JPEG, TIFF, PNG, WebP, GIF and HEIC still load, while JPEG 2000, PDF and SVG are refused. The image recipe runs with the flag on. JPEG 2000 and PDF need it off, so they get recipes that block every other loader. SVG isn't rendered. libvips picks its loader from the content (a PDF named `.jpg` is rendered as a PDF), which is why a recipe has to name its loader.

**Still to check:** whether libvips shrinks JPEG 2000, pyramidal TIFF and PDF on load the way it does JPEG, and the output quality of each tool against Hyrax's thumbnails.

### Guardrails
- No Rails, ActiveRecord, ActiveFedora, or Hyrax dependencies in the core service.
- Postgres is the source of truth for request state; Valkey is only a signal:
  - Request status lives in Postgres (`pending`, `running`, `done`, `failed`).
  - Enqueue only after the transaction commits.
  - A periodic reconciler re-enqueues requests stuck in `pending`/`running`, covering Valkey data loss and crashed pods.
  - Jobs are idempotent, so duplicate signals are harmless.
- **Interactive before bulk:** a single upload goes on a separate, higher-weight queue from a migration's thousands of requests, so a bulk job never delays it. Queue order is covered by a test, since inverted priorities went unnoticed in Hyku for a year.
- **Idempotent outputs:** a derivative's storage key comes from the original's checksum and the recipe's version, so a retry or a rerun finds the existing output and skips the work. Only within a tenant: sharing outputs across tenants would reveal that another tenant holds the same file. An output counts as existing only if it was checked and recorded, not because a file is there.
- **Temp files:** each job works in its own directory, created at start and removed in `ensure`, never a shared path under `/tmp`. Originals stream from storage to that directory once; no file is read whole into memory.
- **Subprocess limits:** every tool call has a timeout and runs in its own process group; a job's memory and disk use are bounded so one huge file can't take down a worker.
- File bytes never pass through API pods; workers read and write storage directly.
- Storage adapters implement one small interface so new backends don't touch the core.
- Puma thread-starvation prevention:
  - Sequel `max_connections` ≥ Puma max threads, and ≥ Sidekiq concurrency in workers (Sequel defaults to 4).
  - API requests stay thin: validate, enqueue, read status.
  - Every outbound call (storage, callbacks) has connect/read timeouts; Postgres has `statement_timeout`.
  - Scale with Puma workers (processes) and pods, keeping threads per worker low (~3-5).
  - Expose Puma stats (busy threads, backlog) as metrics.

### Project Layout
File path always matches constant path (`Snarf::Storage::S3` → `lib/snarf/storage/s3.rb`); specs mirror it under `spec/snarf/`.
```
lib/snarf/
  web.rb             # Snarf::Web (Roda app)
  routes/            # Roda hash_branches, one file per resource (not autoloaded)
  recipes/           # one class per derivative type (Snarf::Recipes::Thumbnail, ...)
  sandbox.rb         # Snarf::Sandbox, the only place that starts a tool
  tools/             # argument lists and limits per tool (Snarf::Tools::Vips, ...Ffmpeg, ...Tesseract)
  storage/           # S3, local
  jobs/              # Sidekiq jobs
  models/            # thin Sequel models
config/
  boot.rb            # bundler, logging, DB, Sidekiq, Zeitwerk
  puma.rb
db/migrate/          # Sequel migrations
openapi.yaml         # API contract
bin/web              # start API
bin/worker           # start Sidekiq
bin/console
```

### Architecture
- **Pattern**: Standalone service beside Hyku, replacing one component (derivative generation), not the repository.
- **Phase 1**: The sandbox, proven end to end with the simplest recipe: image thumbnails for one Hyku tenant, behind a per-tenant switch, with Hyrax's derivative job as the fallback.
- **Phase 2**: Audio and video access copies, PDF and office thumbnails, extracted text.
- **Phase 3**: OCR and page images for IIIF Print, then characterization, which shares the same download and the same unmaintained upstream.
- **Hyku side**: a small gem loaded in Hyku replaces the work of Hyrax's derivative job with a request to the service, and records the results as Hyrax file metadata when the callback arrives. Everything else in Hyku stays as it is.

---

## Core Requirements

### Primary Use Cases
1. **Upload**: A student or staff member uploads one file; its thumbnail exists within seconds, even while a migration runs.
2. **Bulk**: A migration or reindex requests derivatives for thousands of files; they're produced at a predictable rate without starving uploads.
3. **Regenerate**: A recipe changes (a larger thumbnail, a new video profile); the affected derivatives are regenerated in the background, by tenant and type.

### Derivative types
| Source | Derivatives | Replaces |
|---|---|---|
| Image | Thumbnail | Hyrax image derivatives |
| PDF | Thumbnail, extracted text | Hyrax PDF derivatives |
| Office document | Thumbnail, extracted text (through PDF) | Hyrax office derivatives |
| Audio | MP3 and OGG access copies | Hyrax audio derivatives |
| Video | MP4 and WebM access copies, thumbnail | Hyrax video derivatives |
| PDF or page image (phase 3) | Page images, plain text, hOCR, word coordinates | IIIF Print derivatives |

The outputs match what Hyrax produces today (formats, sizes and file metadata uses), so Hyku's display needs no change.

### Scale Requirements
- **Throughput**: at least 10,000 image derivatives an hour from a migration, scaling linearly with worker pods.
- **Interactive latency**: a single image's thumbnail within 30 seconds of the request, even while a migration's requests are queued.
- **Files**: originals from a few KB to tens of GB; video and large TIFFs must not need memory in proportion to their size.

---

## Technical Requirements

### Storage
- **S3/MinIO** (primary): reads originals where the repository keeps them, writes derivatives under `<tenant>/<file id>/<recipe>/<version>`. The file id is the repository's opaque id, never a filename.
- **Local filesystem**: for tests, and for repositories whose originals are still on EFS.
- Derivatives in S3 are served by the repository through presigned URLs or a CDN, not proxied through Rails.

### Database
- **Primary Database**: PostgreSQL
- **Tables**:
  - `derivative_requests` (tenant, source file, checksum, recipe, priority, status, attempts, timings)
  - `derivatives` (request, storage key, MIME type, size, checksum, use)
  - `recipes` (name, version, parameters), so a recipe change is a new version and old outputs stay valid until regenerated
  - `tenants` (storage locations, callback URL, credentials reference)
  - `request_errors` (request, tool, exit status, stderr excerpt, category)

### Multi-Tenancy
- **Isolation**: every request carries a `tenant_id`; storage keys are prefixed by tenant, and a tenant's credentials can read only its own bucket or prefix.
- **Fairness**: one tenant's migration can't consume every worker; bulk requests are rate-limited per tenant.

---

## Functional Requirements

### Pipeline
1. **Request**: the repository sends the original's location, checksum, claimed MIME type, an opaque submitter id and the derivatives it wants, with a priority (`interactive` or `bulk`). It doesn't send the filename.
2. **Fetch**: the runner streams the original to the job directory, checking its checksum and size limit.
3. **Identify**: the type is detected from the content, then dimensions, pages or duration are checked against the recipe's limits.
4. **Generate**: each recipe runs its tools in the sandbox, writing to the job directory.
5. **Check**: the runner confirms each output is non-empty, within its size limit and the type the recipe promises.
6. **Store**: outputs are uploaded to their storage keys; recorded outputs are skipped.
7. **Report**: the service records the results and calls the repository back, signed, with each derivative's key, MIME type, size, checksum and use.

### Error Handling
- **Categorized failures**: unreadable original, unsupported format, limit exceeded, tool failure, tool crash, tool timeout, storage error, callback error.
- **Retries**: transient errors (storage, callback, timeout) retry with backoff; a corrupt, unsupported or over-limit original fails once and is reported. A tool crash is retried once, then held for review, since a crash can be an attack.
- **Partial success**: a file whose video copy fails still gets its thumbnail.
- **Visible**: per-request errors are in `request_errors` and the API; failure rates by tool and type are metrics.

### API
- **REST API**:
  - POST /api/derivatives (request derivatives for one file, or a batch)
  - GET /api/derivatives/:id (status and outputs)
  - GET /api/derivatives?tenant=&status= (list, paginated)
  - POST /api/regenerations (regenerate by tenant, recipe and version)
- **Callbacks**: POST to the tenant's callback URL, signed with a shared secret; retried until acknowledged.
- **Authentication**: API keys or JWT per tenant
- **Rate Limiting**: per tenant and per submitter, separately for interactive and bulk
- **Documentation**: OpenAPI spec is the source of truth; browsable docs at `/docs`

---

## Non-Functional Requirements

### Performance
- **Memory**: bounded per job regardless of file size (libvips streaming, ffmpeg)
- **Concurrency**: several threads per worker, since tools run outside Ruby's VM lock; scale by pods
- **Latency**: interactive requests start within seconds whatever the bulk backlog

### Reliability
- **Resumable**: crashed pods and lost signals are recovered by the reconciler
- **Idempotent**: rerunning a request doesn't duplicate outputs or callbacks the repository acts on twice
- **No leaks**: no temp files outlive their job, checked by a test that counts files before and after

### Security
- **Authentication**: Secure API access
- **Untrusted files**: every requirement in the Threat model applies to every recipe, with no trusted-uploader exception.
- **Least privilege**: the runner's credentials for a job reach only that original and that output prefix, and expire with the job.
- **Patching**: tools are the attack surface, so the sandbox image is rebuilt and scanned weekly, and each output records the tool versions that made it. Dependabot covers the gems and the base image, not the packages inside it.
- **Input Validation**: storage keys and callback URLs are validated (no path traversal, no callbacks to internal addresses)

### Testing
- **Framework**: RSpec
- **Coverage**: 100% line and branch coverage of `lib/` (SimpleCov), enforced in CI
- **Types**: unit tests, tool integration tests against the sample corpus, end-to-end tests through MinIO
- **Hostile corpus**: files with misleading types, oversized dimensions, truncated data, playlists that name other files and URLs, and filenames full of shell syntax sent to the API. CI proves each is refused or contained.
- **Sandbox escape checks**: a test tool inside the sandbox tries to reach the network, read credentials, see another job's files and exceed each limit, and must fail at all of them.
- **Comparison**: for each supported format, outputs are compared with Hyrax's for the same sample files

### Logging
- **Where things go**:
  - Application logs (debugging/ops): `semantic_logger`, JSON to stdout, collected by the cluster. Disposable.
  - Per-request errors: `request_errors` table.
- **One logger**: Sequel, Sidekiq, Puma, and Roda request logs all routed through `semantic_logger`; async appender so logging never blocks request threads.
- **Context**: every job and request tagged with `tenant_id`, `derivative_request_id`, and `request_id`; `X-Request-Id` passed into Sidekiq job args to correlate API calls with background work.
- **Never log**: API keys, JWTs, presigned URLs, storage tokens, extracted text. Tool stderr is attacker-influenced: truncate and escape it.
- **Levels**: `error` needs a human; `warn` degraded but continuing; `info` lifecycle events; `debug` everything else.

### Deployment
- **Containerization**: separate API (Puma) and worker (Sidekiq) images from one Dockerfile; the worker image carries the tools
- **Orchestration**: Kubernetes
- **Configuration**: Environment variables, config files, kubernetes secrets injected via 1password
- **Scaling**: worker pods scaled from queue depth, interactive and bulk separately
- **Monitoring**: Health checks, metrics endpoint

---

## Constraints
1. **No display changes**: Hyku finds and shows the service's derivatives the way it finds Hyrax's.
2. **Reversible**: a tenant can switch back to Hyrax's derivative job at any time.
3. **Approachability**: code must be maintainable by junior developers; one class per recipe and per tool.
4. **Measured**: every claim of speed or reliability is checked against Hyrax on the same files.

---

## Out of Scope (For Now)
- Serving derivatives or IIIF image tiles (Hyku keeps serving them)
- Metadata, imports and migration (see `notes/migration.md`)
- Preservation (fixity checks, preservation copies)
- Video streaming formats (HLS, DASH)

---

## Success Criteria
1. One Hyku tenant's image thumbnails come from the service, with Hyrax's job as fallback.
2. No first-attempt failures over 10,000 images (Hyrax: 8%).
3. A staff upload's thumbnail arrives within 30 seconds while a migration runs (Hyrax: median 12.7 minutes during a 2,000-work import).
4. Image derivatives cost no more worker time per file than Hyrax's with libvips, sandbox included.
5. No derivatives or temp files on EFS for that tenant.
6. The hostile corpus and sandbox escape checks pass in CI and on the target cluster.
