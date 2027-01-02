# MCParks Wiki

Docker image for [mcparks.wiki](https://www.mcparks.wiki). It's the official `mediawiki:stable-fpm` image with nginx, cron, a job runner and a handful of extensions baked in, all run by supervisord in a single container.

## How it fits together

- **Image build** (`Dockerfile`): installs nginx, cron and supervisor, runs `scripts/extensionInstaller.sh` to clone extensions and run composer, then copies in `config/` (over the root filesystem) and `LocalSettings.php`.
- **On container start** (`scripts/entrypoint.sh`):
  - runs MediaWiki's database updater, once per new container (`scripts/updateDatabase.sh`),
  - generates the sitemap and adds it to `robots.txt`,
  - starts supervisord.

  When `DEBUG=true`, it skips the sitemap step.
- **supervisord** runs nginx, php-fpm, cron (rebuilds the sitemap nightly) and `scripts/jobRunner.sh` (processes the MediaWiki job queue, since `$wgJobRunRate = 0`).
- **CI** (`.github/workflows/build-docker.yaml`): every push builds the image, tests it with `tests/smoke.sh`, and if that passes pushes it to `ghcr.io/thealmightyzach/mcparkswiki`, tagged by branch (so `main` → `:main`) and by commit (`:sha-xxxxxxx`).

### Settings split

| File | What's in it |
| --- | --- |
| `LocalSettings.php` | Wiki-specific config: skins, extensions, permissions, logos, SMTP, S3, Discord. Baked into the image. |
| `config/var/www/html/CommonSettings.php` | Generic plumbing that's the same everywhere: DB connection, sitename/server/secret from env, URL paths, proxy IP handling. Baked into the image. |

Settings changes go live when the new image is deployed: push, wait for CI to build it, then pull it and recreate the container. Restarting the old container isn't enough.

## Environment variables

| Variable | Used for |
| --- | --- |
| `MW_SITENAME`, `MW_SERVER`, `MW_SECRET` | Site name, public URL, `$wgSecretKey` (32 chars) |
| `DB_HOST`, `DB_NAME`, `DB_USER`, `DB_PASS` | MariaDB/MySQL connection |
| `SMTP_HOST`, `SMTP_PORT`, `SMTP_DOMAIN`, `SMTP_USERNAME`, `SMTP_PASSWORD`, `SMTP_SENDER` | Outgoing email |
| `S3_NAME`, `S3_REGION`, `S3_KEY`, `S3_SECRET`, `S3_DOMAIN`, `S3_PREFIX` | File uploads stored in S3 (AWS extension) |
| `DISCORD_WEBHOOK` | Recent-changes feed to Discord |
| `DB_AUTO_UPDATE` | `false` = don't run the database updater on start. Use it when pointing a test image at the production database |
| `DEBUG` | `true` = show error details in the browser, and don't build the sitemap on start. Unset or `false` = production |

## Running locally

1. Copy `docker-compose.example.yaml` to `docker-compose.yaml` and change the passwords and `MW_SECRET`.
2. To test local `LocalSettings.php` changes, uncomment the volume mount so your copy is used instead of the one in the image.
3. `docker compose up -d`, then open http://localhost:8080.

An empty database won't have any MediaWiki tables, so the easiest route is loading a dump from prod into the `database` container. The container updates the schema to match its MediaWiki version and extensions when it's first created. To run the updater by hand:

```bash
docker exec -it mediawiki php maintenance/run.php update --quick
```

To test image changes (Dockerfile, scripts, extensions), build locally and point the compose file at it:

```bash
docker build -t mcparkswiki:dev .
```

## Extensions

Bundled with MediaWiki, plus these extras cloned at build time:

- [Discord](https://www.mediawiki.org/wiki/Extension:Discord) (`mw-discord`)
- [AWS](https://www.mediawiki.org/wiki/Extension:AWS) (`mediawiki-aws-s3`)
- [TabberNeue](https://www.mediawiki.org/wiki/Extension:TabberNeue)
- [Disambiguator](https://www.mediawiki.org/wiki/Extension:Disambiguator)
- [MobileFrontend](https://www.mediawiki.org/wiki/Extension:MobileFrontend)

### Adding or updating one

1. Add or update the repo in the `repos` array in `scripts/extensionInstaller.sh`: `["git url"]="REF [DIRECTORY]"`. Use `$MW_BRANCH` if the extension has `REL1_xx` branches, otherwise pin a tag or full commit hash. Set `DIRECTORY` when the repo name isn't the extension name (e.g. the `mediawiki-extensions-*` mirrors).
2. Load it with `wfLoadExtension(...)` in `LocalSettings.php`.
3. Push, then deploy the new image. It contains both the extension and the settings that load it.

`$MW_BRANCH` follows the MediaWiki version in the `Dockerfile`, so a major bump moves those extensions automatically. If one doesn't have a branch for the new version yet, the build fails instead of shipping a mismatch. AWS is pinned to a release tag and TabberNeue to a commit, so check both for new releases when bumping MediaWiki.

## Testing

CI runs `tests/smoke.sh` against every image before publishing it. It starts the image with an empty database and a stand-in for Discord, waits for the health check, then logs in, edits a page and uploads a file. If any of that fails, the image isn't published and the container logs are in the CI output.

It stores uploads locally, so it doesn't cover S3. To run it yourself (needs Docker, `curl` and `jq`):

```bash
docker build -t mcparkswiki:dev .
bash tests/smoke.sh mcparkswiki:dev
```

## Deploying and rolling back

Every pushed commit gets its own image tag, `:sha-` plus the first 7 characters of the commit. Use one of those in your compose file to control exactly what runs:

```yaml
image: ghcr.io/thealmightyzach/mcparkswiki:sha-xxxxxxx
```

To roll back, put the previous tag back and recreate the container. **Back up the database before deploying a MediaWiki upgrade.** The new container updates the schema as soon as it starts, and going back to an older MediaWiki version after that isn't supported.

If the updater fails, the wiki still starts. Look for `Database updates FAILED` in the logs, fix the cause, then restart the container to try again.

nginx, php-fpm and the job runner restart if they crash. The container's health check loads the wiki's API, so `docker ps` shows it as `unhealthy` if nginx, PHP or the database is down. Docker only reports this, it doesn't restart the container.

## Logs

MediaWiki exceptions, PHP errors and file/S3 errors go to the container logs:

```bash
docker logs -f mediawiki
```

## Misc

- Dependabot keeps the GitHub Actions versions up to date.
- Sitemap lives at `/sitemap.xml` (symlink to the generated index), regenerated at midnight by cron and on every start.
