# Running Imago in Docker

One image, three targets (`Dockerfile`), in the same shape as the other stacks on the host:

| Target | Used by                                     | Code                                   |
| ------ | ------------------------------------------- | -------------------------------------- |
| `dev`  | `docker-compose.yml`, on your machine       | mounted, so an edit is live            |
| `prod` | `compose.prod.yml`, on the server: `im-app` | baked in, with the built client bundle |
| `web`  | `compose.prod.yml`, on the server: nginx    | `public/` only, copied from `prod`     |

Both start from `base`. That is PHP 8.5.12 with `pdo_mysql`, `pdo_sqlite`, `intl`, `mbstring`, `pcntl` and `zip`, plus Composer and Node 22. Node is in the image because Wayfinder's Vite plugin runs `php artisan`.

There is no SSR target, no queue worker and no scheduler. The kit ships no SSR entry, nothing is queued (`QUEUE_CONNECTION=sync` in both stacks) and nothing is scheduled. No GD or exif either: photos are read and rendered in the browser and never reach the server.

## The local stack

| Service   | What it does                                           | On your machine       |
| --------- | ------------------------------------------------------ | --------------------- |
| `app`     | PHP-FPM                                                | —                     |
| `nginx`   | serves `public/`, hands PHP to `app`                   | http://localhost:8085 |
| `node`    | Vite, builds and the gate. Idle until you exec into it | Vite on 5176          |
| `mysql`   | MySQL 8.4, as production                               | 3313                  |
| `mailpit` | catches mail. Profile `mail`                           | http://localhost:8028 |

The ports are offset from yhn-dev-side's (8082, 3310, 5173), arcadia's (8083, 3311, 5174, 8026) and intelcrypt's (8084, 3312, 5175, 8027), so all four stacks run at once.

The PHP containers take their database, URL, queue and mail settings from `docker-compose.yml` (`x-app-env`), not from `.env`, because a real environment variable wins over `.env`. So `.env` needs only an `APP_KEY`, and it keeps working outside Docker (Herd, on SQLite).

## First run

```bash
cp .env.example .env                        # skip if .env exists
docker compose up -d
docker compose exec app composer install
docker compose exec app php artisan key:generate   # skip if .env has a key
docker compose exec app php artisan migrate
docker compose exec mysql agent-ro-grants
docker compose exec node npm ci
docker compose exec node npm run build
```

Then open http://localhost:8085. For hot reload instead of a build, run `docker compose exec node npm run dev`.

## The gate

```bash
docker compose exec node composer ci:check
```

Run it in `node`, not `app`. The gate runs Node tools (`vp check`, `vue-tsc`), and only `node` has the Linux `node_modules`.

Tests run on in-memory SQLite wherever you run them. `phpunit.xml` forces that with `force="true"` and `<server>` entries over the stack's `DB_CONNECTION=mysql`. Without them, `RefreshDatabase` would wipe the dev database.

## The MySQL accounts

The same three as production, created on the volume's first start (`docker/mysql/01-users.sh`):

| Account     | May                                                                  |
| ----------- | -------------------------------------------------------------------- |
| `root`      | everything (locally with a password; on the server, the socket only) |
| `imago_app` | everything on the `imago` database. This is the application's user   |
| `agent_ro`  | `SELECT` on every table except `users` and `passkeys`                |

**Run `docker compose exec mysql agent-ro-grants` after every `migrate` that adds a table.** MySQL cannot grant a database minus some tables, so the grants go table by table. A table that will hold a secret goes into the script's `excluded` list, and into the server's list before it is deployed.

## Production

`compose.prod.yml` runs on a host that already provides the shared platform. That is one Caddy (TLS, on the external `edge` network) and one MySQL (on the external `db` network). Each project runs in its own stack under `/srv/apps/<project>`.

```
  Caddy (platform) ──edge──► imago-web (nginx: public/)
                                  │ fastcgi
                                  ▼
                              im-app (PHP-FPM) ──db──► platform MySQL
```

- **No `ports:` anywhere.** Docker bypasses the host firewall, so a published port is public.
- **Service names are prefixed** (`im-app`, `im-web`). A service name is a DNS name on every network it joins, and every stack shares `edge` and `db`.
- **The database host is `platform-mysql-1`**, not `mysql`.
- **Configuration is `.env` through `env_file`**, copied from `docker/prod/env.example`. Write values literally, never `${OTHER}`. It is read when a container is created, so after an edit run `up -d`, not `restart`.
- **Each PHP container caches for itself.** `docker/prod/entrypoint.sh` runs `php artisan optimize` on every start.
- **All PHP containers run as `www-data`.** Migrations are a deploy step, never run on start.
- **Cache and sessions are the database; the queue is `sync`.** There is no Redis on the host and no worker in the stack. Adding a queued job means adding a worker service and switching `QUEUE_CONNECTION` together.
- **Behind the proxy** the app trusts `X-Forwarded-*` from private ranges only (`bootstrap/app.php`). Without that, every URL it builds would be `http://`.
- Images are built **on the server**.

### First deploy

Create the database and its user once in the platform MySQL, as root:

```sql
CREATE DATABASE imago CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER 'imago'@'%' IDENTIFIED BY '…';
GRANT ALL PRIVILEGES ON imago.* TO 'imago'@'%';
```

Then, in a checkout at `/srv/apps/imago`:

```bash
cp docker/prod/env.example .env && chmod 600 .env        # fill it in; APP_KEY below

docker compose -f compose.prod.yml build
docker compose -f compose.prod.yml run --rm --no-deps --entrypoint php im-app artisan key:generate --show
#   paste the key into .env as APP_KEY

docker compose -f compose.prod.yml up -d
docker compose -f compose.prod.yml exec im-app php artisan migrate --force
```

The Caddy site file is `docker/prod/caddy/imago.yhndevside.com.caddy`. It goes into the platform's `caddy/sites/` once DNS points at the host, followed by a Caddy reload.

### Updating

```bash
docker compose -f compose.prod.yml build
docker compose -f compose.prod.yml up -d
docker compose -f compose.prod.yml exec im-app php artisan migrate --force
```

## Traps

- **PHP 8.5 has OPcache built in.** Listing `opcache` in `docker-php-ext-install` fails the build.
- **`vp check` formats YAML and Markdown too.** Run `npm run check:fix` after editing a compose file or a doc, or the gate fails on formatting.
- **Locally, the production stack and this one share the project name `imago`.** `compose.prod.yml` is for the server. Building its images here is fine; running `up` with it here is not.
- **`node_modules` lives in a volume**, not in your machine's folder. The native binaries of vite-plus, Lightning CSS and Tailwind are per platform.
