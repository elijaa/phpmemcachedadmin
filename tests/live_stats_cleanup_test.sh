#!/usr/bin/env bash
set -euo pipefail

SOURCE_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
TEST_ROOT=$(mktemp -d /tmp/phpmemcachedadmin-regression.XXXXXX)
APP_DIR="$TEST_ROOT/app"
PORT="${TEST_PORT:-18100}"
BASE_URL="http://127.0.0.1:$PORT"
SERVER_PID=""

MEMCACHED_PID=""

cleanup() {
    if [ -n "$SERVER_PID" ]; then
        kill "$SERVER_PID" 2>/dev/null || true
        wait "$SERVER_PID" 2>/dev/null || true
    fi
    if [ -n "$MEMCACHED_PID" ]; then
        kill "$MEMCACHED_PID" 2>/dev/null || true
        wait "$MEMCACHED_PID" 2>/dev/null || true
    fi
    rm -rf -- "$TEST_ROOT"
}
finish() {
    result=$?
    if [ "$result" -ne 0 ]; then
        printf '\n--- PHP server log ---\n'
        tail -n 80 "$TEST_ROOT/server.log" >&2
        printf '\n--- Runtime files ---\n'
        find "$APP_DIR/Temp" "$TEST_ROOT/external" \
            -maxdepth 1 -ls >&2
    fi
    cleanup
    exit "$result"
}
trap finish EXIT

fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

pass() {
    printf 'PASS: %s\n' "$1"
}

mkdir "$APP_DIR"

# Copy application code, excluding local configuration and runtime files.
tar -C "$SOURCE_DIR" \
    --exclude='./.git' \
    --exclude='./Temp' \
    --exclude='./tests' \
    --exclude='./Config/Memcache.php' \
    --exclude='./bisect_test.sh' \
    -cf - . | tar -C "$APP_DIR" -xf -

mkdir "$APP_DIR/Temp"
mkdir "$TEST_ROOT/external"

# Use the sample configuration without requiring a memcached backend.
php -r '
    $config = require $argv[1];
    $config["servers"] = array("Default" => array());
    file_put_contents(
        $argv[2],
        "<?php\nreturn " . var_export($config, true) . ";\n"
    );
' "$APP_DIR/Config/Memcache.sample.php" "$APP_DIR/Config/Memcache.php"

# Let the OS select an available local port unless explicitly supplied.
if [ -z "${TEST_PORT:-}" ]; then
    PORT=$(php -r '
        $socket = stream_socket_server("tcp://127.0.0.1:0");
        if ($socket === false) {
            exit(1);
        }
        $address = stream_socket_get_name($socket, false);
        echo substr(strrchr($address, ":"), 1);
    ')
    BASE_URL="http://127.0.0.1:$PORT"
fi

(
    cd "$APP_DIR"
    exec php -d opcache.enable=0 \
        -S "127.0.0.1:$PORT"
) >"$TEST_ROOT/server.log" 2>&1 &
SERVER_PID=$!

# This command reaches the default initialization branch.
STATS_URL="$BASE_URL/stats.php?request_command=regression_test"

READY=false
for ((attempt = 0; attempt < 50; attempt++)); do
    if ! kill -0 "$SERVER_PID" 2>/dev/null; then
        cat "$TEST_ROOT/server.log" >&2
        fail "test server exited"
    fi
    if curl -fsS "$STATS_URL" -o /dev/null 2>/dev/null; then
        READY=true
        break
    fi
    sleep 0.1
done
if [ "$READY" != true ]; then
    cat "$TEST_ROOT/server.log" >&2
    curl -sS --max-time 5 "$STATS_URL" >&2 || true
    fail "test server did not become ready"
fi

# First test an external path already stored in an old configuration.
touch "$TEST_ROOT/external/live_stats.external"
touch -d '2 days ago' "$TEST_ROOT/external/live_stats.external"

php -r '
    $config = require $argv[1];
    $config["file_path"] = $argv[2];
    file_put_contents(
        $argv[1],
        "<?php\nreturn " . var_export($config, true) . ";\n"
    );
' "$APP_DIR/Config/Memcache.php" "$TEST_ROOT/external/"

curl -fsS "$STATS_URL" -o /dev/null
[ -f "$TEST_ROOT/external/live_stats.external" ] \
    || fail "stored external path allowed file deletion"
pass "stored external path cannot redirect cleanup"

# Verify that configuration requests cannot restore an external path.
curl -fsS -X POST "$BASE_URL/configure.php" \
    --data-urlencode 'request_write=live_stats' \
    --data-urlencode 'refresh_rate=2' \
    --data-urlencode 'memory_alert=90' \
    --data-urlencode 'hit_rate_alert=90' \
    --data-urlencode 'eviction_alert=90' \
    --data-urlencode "file_path=$TEST_ROOT/external/" \
    -o "$TEST_ROOT/configure-response.html"

php -r '
    $config = require $argv[1];
    exit($config["file_path"] === "Temp/" ? 0 : 1);
' "$APP_DIR/Config/Memcache.php" \
    || fail "configuration accepted an external path"
pass "configuration saves the fixed temporary directory"

# Verify cleanup preserves fresh dumps, unrelated files and symlinks.
TEST_HASH=$(php -r 'echo md5("Default");')
OLD_NAME="live_stats.1$TEST_HASH"
FRESH_NAME="live_stats.2$TEST_HASH"
LINK_NAME="live_stats.3$TEST_HASH"

touch "$APP_DIR/Temp/keep.txt"
touch "$APP_DIR/Temp/live_stats.unrelated"
touch "$APP_DIR/Temp/$OLD_NAME"
touch "$APP_DIR/Temp/$FRESH_NAME"

touch -d '2 days ago' \
    "$APP_DIR/Temp/keep.txt" \
    "$APP_DIR/Temp/live_stats.unrelated" \
    "$APP_DIR/Temp/$OLD_NAME"

ln -s "$TEST_ROOT/external/live_stats.external" \
    "$APP_DIR/Temp/$LINK_NAME"

curl -fsS -D "$TEST_ROOT/headers.txt" "$STATS_URL" -o /dev/null

[ -f "$APP_DIR/Temp/keep.txt" ] || fail "unrelated file deleted"
pass "unrelated old file preserved"

[ -f "$APP_DIR/Temp/live_stats.unrelated" ] \
    || fail "nonmatching file deleted"
pass "nonmatching old file preserved"

[ -f "$APP_DIR/Temp/$FRESH_NAME" ] || fail "fresh dump deleted"
pass "fresh dump with a valid filename preserved"

[ ! -e "$APP_DIR/Temp/$OLD_NAME" ] || fail "expired dump remains"
pass "expired dump removed"

[ -L "$APP_DIR/Temp/$LINK_NAME" ] \
    && [ -f "$TEST_ROOT/external/live_stats.external" ] \
    || fail "symlink or external target removed"
pass "symlink with a valid filename and its target preserved"

COOKIE_NAME=$(sed -n \
    's/^Set-Cookie: \(live_stats_id[^=]*\)=.*/\1/p' \
    "$TEST_ROOT/headers.txt" | head -n 1)

[ -n "$COOKIE_NAME" ] || fail "session cookie missing"

STATUS=$(curl -sS --cookie "$COOKIE_NAME=invalid" \
    -o /dev/null -w '%{http_code}' "$STATS_URL")

[ "$STATUS" = 400 ] || fail "invalid cookie was not rejected"
pass "invalid cookie rejected"

# Capture a real identifier generated by the application.
curl -fsS -D "$TEST_ROOT/session-headers.txt" \
    "$STATS_URL" -o /dev/null

COOKIE_PAIR=$(sed -n \
    's/^Set-Cookie: \(live_stats_id[^;]*\);.*/\1/p' \
    "$TEST_ROOT/session-headers.txt" | head -n 1)

[ -n "$COOKIE_PAIR" ] || fail "generated session cookie missing"

SESSION_ID="${COOKIE_PAIR#*=}"
DUMP="$APP_DIR/Temp/live_stats.$SESSION_ID"
AJAX_URL="$BASE_URL/stats.php?request_command=live_stats"

# A real generated cookie must be accepted, and the dump must contain JSON.
STATUS=$(curl -sS --cookie "$COOKIE_PAIR" \
    -o "$TEST_ROOT/ajax-response.html" \
    -w '%{http_code}' "$AJAX_URL")

[ "$STATUS" = 200 ] || fail "valid session rejected"

php -r '
    $data = json_decode(file_get_contents($argv[1]), true);
    exit(json_last_error() === JSON_ERROR_NONE && is_array($data) ? 0 : 1);
' "$DUMP" || fail "dump is not valid JSON"
pass "generated cookie and JSON round trip accepted"

# Invalid cookies must be rejected before accessing a dump.
for BAD_VALUE in \
    '../outside' \
    '123/../outside' \
    "$(printf '1%.0s' {1..100})" \
    '12300000000000000000000000000000000'
do
    STATUS=$(curl -sS --cookie "$COOKIE_NAME=$BAD_VALUE" \
        -o /dev/null -w '%{http_code}' "$STATS_URL")
    [ "$STATUS" = 400 ] || fail "malformed cookie accepted"
done
pass "path-like, oversized and wrong-cluster cookies rejected"

STATUS=$(curl -sS --cookie "${COOKIE_NAME}[]=invalid" \
    -o /dev/null -w '%{http_code}' "$STATS_URL")
[ "$STATUS" = 400 ] || fail "array cookie was not rejected"
pass "array cookie rejected"

# Missing, malformed and scalar dumps must fail cleanly.
rm -- "$DUMP"
STATUS=$(curl -sS --cookie "$COOKIE_PAIR" \
    -o /dev/null -w '%{http_code}' "$AJAX_URL")
[ "$STATUS" = 409 ] || fail "missing dump was not rejected"
pass "missing dump rejected"

for CONTENT in 'not-json' 'null' '"text"' 'a:0:{}'; do
    printf '%s' "$CONTENT" > "$DUMP"
    STATUS=$(curl -sS --cookie "$COOKIE_PAIR" \
        -o /dev/null -w '%{http_code}' "$AJAX_URL")
    [ "$STATUS" = 409 ] || fail "invalid dump was not rejected"
done
pass "malformed, scalar and legacy serialized dumps rejected"

# Reading must reject a symlink.
rm -- "$DUMP"
printf 'external target must remain unchanged\n' \
    > "$TEST_ROOT/external/write-target"
cp "$TEST_ROOT/external/write-target" "$TEST_ROOT/expected-target"

ln -s "$TEST_ROOT/external/write-target" "$DUMP"

STATUS=$(curl -sS --cookie "$COOKIE_PAIR" \
    -o /dev/null -w '%{http_code}' "$AJAX_URL")
[ "$STATUS" = 409 ] || fail "symlink read was not rejected"
pass "symlink read rejected"

# Initialization must replace the link rather than overwrite its target.
curl -fsS --cookie "$COOKIE_PAIR" "$STATS_URL" -o /dev/null

cmp -s "$TEST_ROOT/external/write-target" "$TEST_ROOT/expected-target" \
    || fail "write followed the destination symlink"
[ ! -L "$DUMP" ] || fail "destination symlink was not replaced"
pass "atomic write preserves external symlink target"

# A directory at the destination must cause a controlled write failure.
rm -- "$DUMP"
mkdir "$DUMP"

STATUS=$(curl -sS --cookie "$COOKIE_PAIR" \
    -o /dev/null -w '%{http_code}' "$STATS_URL")
[ "$STATUS" = 500 ] || fail "directory destination was not rejected"
rmdir "$DUMP"

if find "$APP_DIR/Temp" -maxdepth 1 -name '.live_stats-*' \
    -print -quit | rg -q .; then
    fail "failed write left a temporary file"
fi
pass "failed replacement cleans up temporary file"

# Missing Temp and a symlinked Temp must both fail closed.
mv "$APP_DIR/Temp" "$APP_DIR/Temp.saved"

STATUS=$(curl -sS "$STATS_URL" -o /dev/null -w '%{http_code}')
[ "$STATUS" = 500 ] || fail "missing Temp directory accepted"
pass "missing Temp directory rejected"

ln -s "$TEST_ROOT/external" "$APP_DIR/Temp"

STATUS=$(curl -sS "$STATS_URL" -o /dev/null -w '%{http_code}')
[ "$STATUS" = 500 ] || fail "symlinked Temp directory accepted"
pass "symlinked Temp directory rejected"

# Remove the test symlink, then restore the real directory.
rm -- "$APP_DIR/Temp"
mv "$APP_DIR/Temp.saved" "$APP_DIR/Temp"

# Reject a dump larger than the supported limit.
php -r '
    $file = fopen($argv[1], "wb");
    if ($file === false) {
        exit(1);
    }
    fwrite($file, str_repeat("x", 8 * 1024 * 1024 + 1));
    fclose($file);
' "$DUMP"

STATUS=$(curl -sS --cookie "$COOKIE_PAIR" \
    -o /dev/null -w '%{http_code}' "$AJAX_URL")

[ "$STATUS" = 409 ] || fail "oversized dump was not rejected"
pass "oversized dump rejected"

# Exercise actual statistics collection and baseline validation.
command -v memcached >/dev/null \
    || fail "memcached is required for the integration checks"

MEMCACHED_PORT=$(php -r '
    $socket = stream_socket_server("tcp://127.0.0.1:0");
    if ($socket === false) {
        exit(1);
    }
    $address = stream_socket_get_name($socket, false);
    echo substr(strrchr($address, ":"), 1);
')

memcached -l 127.0.0.1 -p "$MEMCACHED_PORT" -U 0 -m 16 \
    >"$TEST_ROOT/memcached.log" 2>&1 &
MEMCACHED_PID=$!

READY=false
for ((attempt = 0; attempt < 50; attempt++)); do
    if ! kill -0 "$MEMCACHED_PID" 2>/dev/null; then
        cat "$TEST_ROOT/memcached.log" >&2
        fail "test memcached exited"
    fi

    if php -r '
        $socket = @fsockopen("127.0.0.1", (int) $argv[1], $errno, $error, 0.2);
        if ($socket === false) {
            exit(1);
        }
        stream_set_timeout($socket, 1);
        fwrite($socket, "stats\r\n");
        $line = fgets($socket);
        fclose($socket);
        exit(is_string($line) && strpos($line, "STAT ") === 0 ? 0 : 1);
    ' "$MEMCACHED_PORT"; then
        READY=true
        break
    fi
    sleep 0.1
done
[ "$READY" = true ] || fail "test memcached did not become ready"

# Change only the disposable application's configuration.
php -r '
    $config = require $argv[1];
    $config["stats_api"] = "Server";
    $config["servers"] = array(
        "Default" => array(
            "integration-server" => array(
                "hostname" => "127.0.0.1",
                "port" => (int) $argv[2]
            )
        )
    );
    file_put_contents(
        $argv[1],
        "<?php\nreturn " . var_export($config, true) . ";\n"
    );
' "$APP_DIR/Config/Memcache.php" "$MEMCACHED_PORT"

# Initialize a real sample, replacing the oversized fixture.
curl -fsS --cookie "$COOKIE_PAIR" \
    "$STATS_URL" -o "$TEST_ROOT/initialization-response.html"

php -r '
    $data = json_decode(file_get_contents($argv[1]), true);
    $sample = isset($data["integration-server"])
        ? $data["integration-server"] : null;

    exit(
        is_array($sample)
        && isset($sample["cmd_get"], $sample["uptime"])
        && is_numeric($sample["cmd_get"])
        && $sample["uptime"] > 0
        ? 0 : 1
    );
' "$DUMP" || {
    printf '\n--- Actual dump ---\n'
    printf 'Cookie: %s\nDump: %s\n' "$COOKIE_PAIR" "$DUMP"
    printf 'Dump size: '
    wc -c < "$DUMP"
    head -c 200 "$DUMP"
    printf '\n'
    ls -la "$APP_DIR/Temp"
    printf '\n--- External directory ---\n'
    ls -la "$TEST_ROOT/external"
    printf '\n--- PHP server log ---\n'
    cat "$TEST_ROOT/server.log"
    printf '\n--- Memcached log ---\n'
    cat "$TEST_ROOT/memcached.log"
    printf '\n--- Initialization response ---\n'
    head -c 2000 "$TEST_ROOT/initialization-response.html"
    printf '\n'
    fail "real memcached sample missing"
}
pass "real memcached statistics saved as JSON"

[ ! -e "$TEST_ROOT/external/live_stats.$SESSION_ID" ] \
    || fail "statistics escaped into the external directory"
pass "statistics remain inside Temp after directory restoration"

sleep 1.1

STATUS=$(curl -sS --cookie "$COOKIE_PAIR" \
    -o "$TEST_ROOT/real-stats-response.html" \
    -w '%{http_code}' "$AJAX_URL")

if [ "$STATUS" != 200 ]; then
    printf 'Statistics HTTP status: %s\n' "$STATUS"
    cat "$TEST_ROOT/real-stats-response.html"

    php -r '
        $data = json_decode(file_get_contents($argv[1]), true);
        $skip = array(
            "libevent", "pid", "pointer_size",
            "time", "uptime", "version"
        );

        foreach ($data["integration-server"] as $key => $value) {
            if (!in_array($key, $skip, true) && !is_numeric($value)) {
                echo "\nNonnumeric field: ", $key,
                    " = ", json_encode($value), "\n";
            }
        }
    ' "$DUMP"

    fail "real statistics calculation failed"
fi

grep -q 'integration-server' "$TEST_ROOT/real-stats-response.html" \
    || fail "server missing from statistics output"

if grep -q 'An error has occured' "$TEST_ROOT/real-stats-response.html"; then
    fail "statistics output reports a calculation error"
fi
pass "real statistics round trip rendered successfully"

# Corrupt an additive counter in an otherwise real baseline.
php -r '
    $data = json_decode(file_get_contents($argv[1]), true);
    $data["integration-server"]["cmd_get"] = "not-a-number";
    file_put_contents($argv[1], json_encode($data));
' "$DUMP"

STATUS=$(curl -sS --cookie "$COOKIE_PAIR" \
    -o /dev/null -w '%{http_code}' "$AJAX_URL")

[ "$STATUS" = 409 ] || fail "nonnumeric baseline counter accepted"
pass "nonnumeric baseline counter rejected"

# A nested array must also be rejected before subtraction.
php -r '
    $data = json_decode(file_get_contents($argv[1]), true);
    $data["integration-server"]["cmd_get"] = array(1);
    file_put_contents($argv[1], json_encode($data));
' "$DUMP"

STATUS=$(curl -sS --cookie "$COOKIE_PAIR" \
    -o /dev/null -w '%{http_code}' "$AJAX_URL")

[ "$STATUS" = 409 ] || fail "array baseline counter accepted"
pass "array baseline counter rejected"

# A server absent from the old baseline starts a new baseline.
printf '{}\n' > "$DUMP"

STATUS=$(curl -sS --cookie "$COOKIE_PAIR" \
    -o "$TEST_ROOT/new-baseline-response.html" \
    -w '%{http_code}' "$AJAX_URL")

[ "$STATUS" = 200 ] || fail "missing server baseline was not handled"
pass "missing server baseline handled"

# Reloading the page must replace a legacy serialized dump with JSON.
printf 'a:0:{}' > "$DUMP"

STATUS=$(curl -sS --cookie "$COOKIE_PAIR" \
    -o /dev/null -w '%{http_code}' "$AJAX_URL")
[ "$STATUS" = 409 ] || fail "legacy dump was not rejected"

curl -fsS --cookie "$COOKIE_PAIR" "$STATS_URL" -o /dev/null

php -r '
    $data = json_decode(file_get_contents($argv[1]), true);
    exit(
        json_last_error() === JSON_ERROR_NONE
        && isset($data["integration-server"])
        && is_array($data["integration-server"])
        ? 0 : 1
    );
' "$DUMP" || fail "reload did not recreate a JSON baseline"

STATUS=$(curl -sS --cookie "$COOKIE_PAIR" \
    -o /dev/null -w '%{http_code}' "$AJAX_URL")
[ "$STATUS" = 200 ] || fail "statistics did not recover after reload"
pass "reload recovers from a legacy serialized dump"

# A backend outage must return 503 without overwriting the last sample.
cp "$DUMP" "$TEST_ROOT/baseline-before-outage"

kill "$MEMCACHED_PID"
wait "$MEMCACHED_PID" 2>/dev/null || true
MEMCACHED_PID=""

STATUS=$(curl -sS --max-time 10 --cookie "$COOKIE_PAIR" \
    -o /dev/null -w '%{http_code}' "$AJAX_URL")
[ "$STATUS" = 503 ] || fail "AJAX backend outage was not reported"

cmp -s "$DUMP" "$TEST_ROOT/baseline-before-outage" \
    || fail "AJAX outage overwrote the baseline"

STATUS=$(curl -sS --max-time 10 --cookie "$COOKIE_PAIR" \
    -o /dev/null -w '%{http_code}' "$STATS_URL")
[ "$STATUS" = 503 ] || fail "initialization backend outage was not reported"

cmp -s "$DUMP" "$TEST_ROOT/baseline-before-outage" \
    || fail "initialization outage overwrote the baseline"

pass "backend outage returns 503 and preserves the baseline"

# Detect PHP runtime problems even when HTTP remains 200.
if grep -Eq \
    'PHP (Warning|Notice|Fatal error|Parse error)|Uncaught ' \
    "$TEST_ROOT/server.log"; then
    cat "$TEST_ROOT/server.log" >&2
    fail "PHP runtime errors occurred during regression checks"
fi
pass "no PHP warnings or fatal errors recorded"

printf 'All regression checks passed.\n'
