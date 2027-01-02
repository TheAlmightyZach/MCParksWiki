#!/bin/bash
## Run MediaWiki's database updater once per container, so every deploy applies pending schema changes
# The marker lives in the container's own filesystem: it survives a restart, but not a recreate.
# MediaWiki tracks which updates are already applied, so running this again is safe.
MW_INSTALL_PATH="/var/www/html"
MARKER="/var/lib/mediawiki-db-updated"
ATTEMPTS=5
RETRY_DELAY=10

case "${DB_AUTO_UPDATE,,}" in
    false|0|no|off)
        echo "Database updates: skipped, DB_AUTO_UPDATE is off"
        exit 0
        ;;
esac

if [ -f "$MARKER" ]; then
    echo "Database updates: already done for this container"
    exit 0
fi

# Retry in case the database is still starting
for ((attempt = 1; attempt <= ATTEMPTS; attempt++)); do
    echo "Database updates: running (attempt $attempt of $ATTEMPTS)"
    if php "$MW_INSTALL_PATH/maintenance/run.php" update --quick; then
        touch "$MARKER"
        echo "Database updates: done"
        exit 0
    fi
    if [ "$attempt" -lt "$ATTEMPTS" ]; then
        sleep "$RETRY_DELAY"
    fi
done

echo "ERROR: Database updates FAILED, see the output above. Starting the wiki anyway, will try again on the next start" >&2
exit 1
