# do-your-dailies

## Database (Docker)

```powershell
docker compose up -d postgres
```

### Troubleshooting

- If Docker Desktop is not running, start it and rerun `./validate.ps1`.
- If Docker cannot mount your drive, enable file sharing for the drive in Docker Desktop settings.

## Running several branches at once

`Worktree-Dev.ps1` runs a branch in its own git worktree, with its own in-memory Postgres, API and client. Up to four branches can run beside the main checkout.

```powershell
.\Worktree-Dev.ps1 Up -Branch feature-x -Seed   # worktree + DB + API + client, with sample data
.\Worktree-Dev.ps1 List                          # slots in use and whether they answer
.\Worktree-Dev.ps1 Down -Branch feature-x        # stop, drop the database, remove the worktree
```

- Slot N uses client `http://localhost:300N`, API `http://localhost:808N` and Postgres `localhost:543N`. The main checkout keeps 3000, 8080 and 5432.
- Worktrees, logs and `registry.json` live in `C:\code\do-your-dailies-worktrees`.
- The database is in memory, so it is wiped on `Down`. Run `Up` with `-Seed` to load `dev-seed.json`.
- `Down` will not remove a worktree with uncommitted changes. Commit or discard them, then run `Down` again.

## Server

### Environment variables

- `DATABASE_URL` — required, no default. A Postgres DSN (e.g. `host=localhost user=postgres password=postgres dbname=dailies port=5432 sslmode=disable`). The app fails fast at startup if this is unset. Never commit a real value.
- `PORT` — optional, defaults to `8080`.

### Local execution

```powershell
cd server
cp .env.example .env    # one-time; edit if your local DB differs
docker compose up -d postgres    # from repo root
go run .                 # or `air` for hot reload
```

### Docker execution

```powershell
docker build -t dailies-api -f server/Dockerfile server
docker run --rm -p 8080:8080 -e DATABASE_URL="host=host.docker.internal user=postgres password=postgres dbname=dailies port=5432 sslmode=disable" dailies-api
```

### Migrations

Migrations run automatically on every API boot (`migrations.Migrate(database)` in `main.go`), including in the deployed Cloud Run service. Since Cloud Run can start multiple/concurrent instances, `Migrate` serializes itself with a Postgres transaction-scoped advisory lock (`server/internal/migrations/migrate.go`) so only one instance runs the schema DDL at a time — others block briefly, then their own (idempotent) `AutoMigrate` is a no-op.
