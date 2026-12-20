## Snarf (down)
snarf: to eat (something) quickly or greedily

Derivatives service for Samvera repositories: thumbnails, audio and video access copies, extracted text and OCR, written to object storage. Requirements are in `architecture_requirements/requirements.md`. Snarf began as a migration service; those notes are parked in `notes/migration.md`.

## Running with Docker

```bash
docker compose up
```

Starts Postgres, Valkey, Solr, the API (`web`), and the Sidekiq `worker`. The API is at http://localhost:3000 (`/healthz` for a health check), and the Sidekiq dashboard at http://localhost:3000/jobs (user and password `snarf` in development).

- Code is bind-mounted; restart `web`/`worker` to pick up changes.
- Rebuild after changing `Gemfile` or `Gemfile.lock` (including pulling someone else's change): `docker compose build`. A `Bundler::GemNotFound` on startup means the image is stale.
- Console: `docker compose run --rm web bin/console`
- On Linux, set `UID` and `GID` in `.env` to your own so files created in the container are owned by you.

## Database migrations

Sequel migrations live in `db/migrate/`, named with a UTC timestamp.

| Task | Command |
|---|---|
| Create a migration | `bundle exec rake "db:new_migration[create_widgets]"` |
| Migrate to latest | `bundle exec rake db:migrate` |
| Migrate up or down to a version | `VERSION=20261219083015 bundle exec rake db:migrate` |
| Roll back everything | `VERSION=0 bundle exec rake db:migrate` |

In Docker, prefix with `docker compose run --rm web`. In production, run `bundle exec rake db:migrate` from the `web` image (for example as a Kubernetes Job) before rolling out new pods. The first migration on an empty database logs a `schema_migrations does not exist` error from Sequel's table check; that's expected.

## Tests and checks

Run in Docker with the `test` service, which uses the `snarf_test` database and starts Postgres, Valkey, and Solr if needed: `docker compose run --rm test` runs the specs, and `docker compose run --rm test bundle exec rubocop` runs any other check. You can also run them locally (Ruby version in `Dockerfile`).

| Check | Command |
|---|---|
| Tests | `bundle exec rspec` |
| Style / lint | `bundle exec rubocop` |
| Code smells | `bundle exec reek .` |
| Vulnerable gems | `bundle exec bundle-audit check --update` |

CI runs all four through the same `test` service in `docker-compose.yml`, so CI and local development share one setup. Before the specs it migrates `snarf_test` up, all the way down, and up again, so every migration must roll back cleanly. It also builds the production images. CI runs on every pull request and push to `main`.

The `snarf_test` database is created when the `db` volume is first initialized. If your volume predates that, create it once: `docker compose exec db createdb -U snarf snarf_test`.

`lib/` must have 100% line and branch coverage. Every `rspec` run writes `coverage/index.html`; the minimum is only enforced when `CI` is set, so running a single spec file locally doesn't fail. To check locally: `CI=1 bundle exec rspec`.

### Security scanning and dependency updates

- **CodeQL** scans Ruby and the workflows on every PR, push to `main`, and weekly. Results are under the repo's Security tab.
- **Semgrep** runs the `p/ruby` rules plus project rules in `.semgrep/`. Each rule has a matching `.rb` file of `# ruleid:` / `# ok:` examples that CI tests. To run locally:

  ```bash
  docker run --rm -v "$PWD:/src" -w /src semgrep/semgrep semgrep scan --config p/ruby --config .semgrep --exclude .semgrep --metrics off
  ```

- **Dependabot** (`.github/dependabot.yml`) opens weekly PRs for gems (minor/patch grouped), GitHub Actions, and Docker images in the `Dockerfile` and `docker-compose.yml`. Keep the `Dockerfile`'s `FROM ruby:` tag literal so Dependabot can update it.

## Production images

One `Dockerfile`, one target per process. Images contain production gems only and run as the non-root `snarf` user.

```bash
docker build --target web -t ghcr.io/samvera-labs/snarf-web:TAG .
```

```bash
docker build --target worker -t ghcr.io/samvera-labs/snarf-worker:TAG .
```

## Configuration

| Variable | Default | Notes |
|---|---|---|
| `APP_ENV` | `development` | `production` in production images |
| `DATABASE_URL` | `postgres://localhost/snarf_<APP_ENV>` | Required in production |
| `REDIS_URL` | `redis://localhost:6379` | Valkey for Sidekiq (any Redis-protocol server works) |
| `DB_POOL` | `5` | Keep ≥ `PUMA_THREADS` and Sidekiq concurrency (default 5) |
| `PUMA_THREADS` | `3` | Threads per Puma process |
| `WEB_CONCURRENCY` | `0` | Puma worker processes; `0` runs a single process |
| `PORT` | `3000` | |
| `LOG_LEVEL` | `info` | |
| `LOG_FORMAT` | `json` | `color` for readable dev logs |
| `JOBS_DASHBOARD_USERNAME` | none | Sidekiq dashboard at `/jobs` (basic auth); not mounted unless all three are set |
| `JOBS_DASHBOARD_PASSWORD` | none | |
| `SESSION_SECRET` | none | At least 64 bytes, e.g. `ruby -rsecurerandom -e 'puts SecureRandom.hex(64)'` |
