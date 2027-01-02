#!/bin/bash
## Start the image with an empty database, then log in, edit a page and upload a file like a user would
# Usage: tests/smoke.sh IMAGE (needs docker, curl and jq)
# Uses local file storage and a stand-in for Discord, so it doesn't need real credentials. S3 isn't tested
set -euo pipefail

IMAGE="${1:?Usage: tests/smoke.sh IMAGE}"
PORT="${PORT:-8080}"
URL="http://localhost:$PORT"
TESTS_DIR="$(cd "$(dirname "$0")" && pwd)"
ID="smoke-$$"
TMP="$(mktemp -d)"

# Only used by the throwaway containers below
DB_PASS="db-$RANDOM$RANDOM$RANDOM"
ADMIN_PASS="admin-$RANDOM$RANDOM$RANDOM"

step() { echo "==> $*"; }
fail() { echo "FAILED: $*" >&2; exit 1; }

cleanup() {
    local status=$?
    if [ $status -ne 0 ]; then
        for name in db discord wiki; do
            echo "----- $name logs -----"
            docker logs --tail 200 "$ID-$name" 2>&1 || true
        done
    fi
    docker rm -fv "$ID-wiki" "$ID-discord" "$ID-db" >/dev/null 2>&1 || true
    docker network rm "$ID" >/dev/null 2>&1 || true
    rm -rf "$TMP"
    exit $status
}
trap cleanup EXIT

wait_healthy() { # CONTAINER SECONDS
    local state
    for ((i = 0; i < $2; i += 2)); do
        state="$(docker inspect --format '{{.State.Status}}/{{.State.Health.Status}}' "$1")"
        case "$state" in
            running/healthy) return 0 ;;
            exited/*|dead/*) fail "$1 stopped while starting" ;;
        esac
        sleep 2
    done
    fail "$1 wasn't healthy after $2 seconds (last state: $state)"
}

api() { # CURL ARGS, prints the response and fails on HTTP or API errors
    local response
    response="$(curl -sS --fail-with-body --max-time 60 -b "$TMP/cookies" -c "$TMP/cookies" "$URL/api.php" "$@")" ||
        fail "API request failed: $response"
    jq -e 'has("error") | not' >/dev/null <<< "$response" || fail "API returned an error: $response"
    echo "$response"
}

token() { # TYPE
    api -G -d action=query -d meta=tokens -d "type=$1" -d format=json | jq -er ".query.tokens.$1token"
}

expect_webhook() { # TEXT, messages are sent just after the response so they can lag behind
    for ((i = 0; i < 20; i++)); do
        # Not grep -q, which can fail the pipe by closing it early
        if docker logs "$ID-discord" 2>&1 | grep '^WEBHOOK' | grep -F "$1" >/dev/null; then
            return 0
        fi
        sleep 1
    done
    fail "Discord wasn't notified about $1"
}

step "Starting the database and the Discord stand-in"
docker network create "$ID" >/dev/null
# The aliases are the host names the wiki connects to, since the container names are different on every run
# Same major version as prod
docker run -d --name "$ID-db" --network "$ID" --network-alias db \
    -e MARIADB_DATABASE=wiki -e MARIADB_USER=wiki -e MARIADB_PASSWORD="$DB_PASS" -e MARIADB_RANDOM_ROOT_PASSWORD=1 \
    --health-cmd 'healthcheck.sh --connect --innodb_initialized' --health-interval 2s --health-retries 60 \
    mariadb:11.8 >/dev/null
docker run -d --name "$ID-discord" --network "$ID" --network-alias discord --no-healthcheck -v "$TESTS_DIR/webhook.php:/webhook.php:ro" \
    "$IMAGE" php -S 0.0.0.0:80 /webhook.php >/dev/null
wait_healthy "$ID-db" 120

step "Installing an empty wiki"
# The installer refuses to run next to an existing LocalSettings.php. This only creates the core tables,
# the extension tables are left for the updater that runs when the container starts
docker run --rm --network "$ID" -e DB_PASS="$DB_PASS" -e ADMIN_PASS="$ADMIN_PASS" -e URL="$URL" "$IMAGE" bash -c '
    rm LocalSettings.php &&
    php maintenance/run.php install --dbserver db --dbname wiki --dbuser wiki --dbpass "$DB_PASS" \
        --server "$URL" --scriptpath= --confpath /tmp --pass "$ADMIN_PASS" "Smoke Test" Admin
'

step "Starting the wiki"
docker run -d --name "$ID-wiki" --network "$ID" -p "127.0.0.1:$PORT:80" --health-interval 5s \
    -e DEBUG=false -e MW_SITENAME="Smoke Test" -e MW_SERVER="$URL" -e MW_SECRET="$(printf '%032d' "$RANDOM")" \
    -e DB_HOST=db -e DB_NAME=wiki -e DB_USER=wiki -e DB_PASS="$DB_PASS" \
    -e DISCORD_WEBHOOK=http://discord/webhook \
    "$IMAGE" >/dev/null
wait_healthy "$ID-wiki" 240
docker logs "$ID-wiki" 2>&1 | grep -F 'Database updates: done' >/dev/null || fail "the database updater didn't finish"

step "Logging in"
LOGIN_TOKEN="$(token login)"
api -d action=clientlogin -d format=json -d username=Admin --data-urlencode "password=$ADMIN_PASS" \
    --data-urlencode "loginreturnurl=$URL/" --data-urlencode "logintoken=$LOGIN_TOKEN" > "$TMP/login.json"
jq -e '.clientlogin.status == "PASS"' "$TMP/login.json" >/dev/null || fail "login: $(cat "$TMP/login.json")"
CSRF_TOKEN="$(token csrf)"

step "Editing a page"
api -d action=edit -d format=json -d title=SmokeEdit -d "text=Hello from the smoke test" \
    --data-urlencode "token=$CSRF_TOKEN" > "$TMP/edit.json"
jq -e '.edit.result == "Success"' "$TMP/edit.json" >/dev/null || fail "edit: $(cat "$TMP/edit.json")"
curl -fsS --max-time 60 "$URL/wiki/SmokeEdit" -o "$TMP/page.html"
grep -F 'Hello from the smoke test' "$TMP/page.html" >/dev/null || fail "the edited page doesn't show its text"
expect_webhook SmokeEdit

step "Uploading a file"
base64 -d > "$TMP/upload.png" <<< 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=='
api -F action=upload -F format=json -F filename=SmokeUpload.png -F ignorewarnings=1 \
    --form-string "token=$CSRF_TOKEN" -F "file=@$TMP/upload.png;type=image/png" > "$TMP/upload.json"
jq -e '.upload.result == "Success"' "$TMP/upload.json" >/dev/null || fail "upload: $(cat "$TMP/upload.json")"
# Ask again in a new request, so an upload that got rolled back doesn't pass
FILE_URL="$(api -G -d action=query -d titles=File:SmokeUpload.png -d prop=imageinfo -d iiprop=url -d format=json |
    jq -er '.query.pages[].imageinfo[0].url')" || fail "the wiki has no record of the uploaded file"
curl -fsS --max-time 60 "$FILE_URL" -o "$TMP/download.png"
cmp "$TMP/upload.png" "$TMP/download.png" || fail "the downloaded file differs from the upload"
expect_webhook SmokeUpload

step "All good"
