#!/bin/sh
# relaunch.sh's test: a pretend app, bundles signed with a key made here, and every way a bundle can go: in, going back
# from one that never becomes healthy or stops at once, refused for its signature or its runtime, the older versions
# pruned, planted versions never run, leftovers tidied, and a stop at each moment passed on or ending the launcher.
#
#   sh test/relaunch-test.sh                     the launcher under sh
#   TEST_SH=dash dash test/relaunch-test.sh      under dash
#   TEST_SH="busybox ash" busybox ash test/relaunch-test.sh
#
# Needs what the launcher needs.
set -eu

here=$(cd "$(dirname "$0")/.." && pwd)
# The shell the launcher runs under (word-split on purpose: "busybox ash").
sh_under_test=${TEST_SH:-sh}
T=$(mktemp -d)
launcher_pid=
cleanup() {
    if [ -n "$launcher_pid" ]; then kill "$launcher_pid" 2>/dev/null || true; fi
    rm -rf "$T"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; echo "--- launcher's log:" >&2; cat "$T/log" >&2 || true; exit 1; }

# waitfor WHAT COMMAND: until COMMAND succeeds, at most 30 s.
waitfor() {
    n=0
    until eval "$2"; do
        n=$((n + 1))
        [ "$n" -lt 150 ] || fail "waited for $1"
        sleep 0.2
    done
}

openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$T/key.pem" 2>/dev/null
openssl pkey -in "$T/key.pem" -pubout -out "$T/public.pem"
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$T/other.pem" 2>/dev/null

# version DIR CODE BEHAVIOUR [NAME] [MIN_RUNTIME]: a version of the pretend app, which, by BEHAVIOUR, becomes healthy
# and runs until told to stop ($T/stop-<code>, as if to update) or signalled (good), never becomes healthy (never), or
# stops at once (crash). MIN_RUNTIME "none": its bundle.info doesn't say one.
version() {
    mkdir -p "$1"
    printf 'name=%s\ncode=%s\nversion=0.1.%s\n' "${4:-pretend}" "$2" "$2" > "$1/bundle.info"
    if [ "${5:-1}" != none ]; then echo "minRuntime=${5:-1}" >> "$1/bundle.info"; fi
    echo "$3" > "$1/behaviour"
    cat > "$1/app.sh" <<'EOF'
trap 'exit 143' TERM
case $(cat behaviour) in
    crash) exit 3 ;;
    never) while :; do sleep 0.2; done ;;
esac
: > "$TEST_DIR/healthy-$LAUNCHER_APP_CODE"
while [ ! -f "$TEST_DIR/stop-$LAUNCHER_APP_CODE" ]; do sleep 0.2; done
rm -f "$TEST_DIR/stop-$LAUNCHER_APP_CODE" "$TEST_DIR/healthy-$LAUNCHER_APP_CODE"
exit 0
EOF
}

# stage CODE BEHAVIOUR [KEY] [NAME] [MIN_RUNTIME]: a bundle staged as an app stages it (a folder renamed into place).
stage() {
    rm -rf "$T/build"
    version "$T/build" "$1" "$2" "${4:-pretend}" "${5:-1}"
    tar -czf "$T/bundle.tar.gz" -C "$T/build" .
    mkdir -p "$T/home/staging"
    cp "$T/bundle.tar.gz" "$T/home/staging/bundle.tar.gz"
    openssl dgst -sha256 -sign "${3:-$T/key.pem}" "$T/bundle.tar.gz" | openssl base64 -A > "$T/home/staging/bundle.sig"
    mv "$T/home/staging" "$T/home/staged"
}

outcome() { sed -n "s/^$1=//p" "$T/home/outcome" 2>/dev/null; }

# update CODE: the version running now (CODE) stops as if to update.
update() { : > "$T/stop-$1"; }

version "$T/bundled" 1 good
export TEST_DIR="$T"
export LAUNCHER_RUN="$T/run"
LAUNCHER_APP=pretend LAUNCHER_HOME="$T/home" LAUNCHER_BUNDLED="$T/bundled" LAUNCHER_COMMAND='sh app.sh' \
    LAUNCHER_HEALTH_CHECK='test -f "$TEST_DIR/healthy-$LAUNCHER_APP_CODE"' LAUNCHER_HEALTH_TIMEOUT=4 \
    LAUNCHER_PUBLIC_KEY="$T/public.pem" LAUNCHER_RUNTIME=1 $sh_under_test "$here/relaunch.sh" > "$T/log" 2>&1 &
launcher_pid=$!

waitfor "the bundled version to start" '[ -f "$T/healthy-1" ]'

# In: a good, signed bundle is unpacked and runs, and proves itself.
stage 2 good
update 1
waitfor "version 2 to start" '[ -f "$T/healthy-2" ]'
waitfor "version 2's outcome" '[ "$(outcome result)" = installed ]'
[ "$(outcome version)" = 0.1.2 ] || fail "outcome says $(outcome version), not 0.1.2"
[ -f "$T/home/versions/2/.good" ] || fail "version 2 isn't marked good"

# Going back: one that never becomes healthy is stopped and removed, and version 2 runs again.
stage 3 never
update 2
waitfor "going back from version 3" '[ "$(outcome result)" = rolled-back ]'
[ "$(outcome version)" = 0.1.3 ] || fail "went back from $(outcome version), not 0.1.3"
[ "$(outcome from)" = 0.1.2 ] || fail "went back to $(outcome from), not 0.1.2"
outcome reason | grep -q "wasn't healthy within 4 seconds" || fail "reason: $(outcome reason)"
waitfor "version 2 to run again" '[ -f "$T/healthy-2" ]'
[ ! -d "$T/home/versions/3" ] || fail "version 3 was kept"

# Going back from one that stops at once.
stage 4 crash
update 2
waitfor "going back from version 4" '[ "$(outcome version)" = 0.1.4 ]'
[ "$(outcome result)" = rolled-back ] || fail "version 4: $(outcome result)"
outcome reason | grep -q "stopped before it was healthy" || fail "reason: $(outcome reason)"
waitfor "version 2 to run again" '[ -f "$T/healthy-2" ]'

# Refused: signed with another key.
stage 5 good "$T/other.pem"
update 2
# (Never unpacked, so the launcher can't say its version: the app that staged it knows.)
waitfor "version 5's refusal" '[ "$(outcome result)" = refused ]'
outcome reason | grep -q signature || fail "reason: $(outcome reason)"
waitfor "version 2 to run again" '[ -f "$T/healthy-2" ]'
[ ! -d "$T/home/versions/5" ] || fail "version 5 was unpacked"

# Refused: for a newer runtime, and for another app.
stage 6 good "$T/key.pem" pretend 2
update 2
waitfor "version 6's refusal" '[ "$(outcome version)" = 0.1.6 ]'
outcome reason | grep -q "needs runtime 2" || fail "reason: $(outcome reason)"
waitfor "version 2 to run again" '[ -f "$T/healthy-2" ]'
stage 7 good "$T/key.pem" another
update 2
waitfor "version 7's refusal" '[ "$(outcome version)" = 0.1.7 ]'
outcome reason | grep -q "bundle of another" || fail "reason: $(outcome reason)"
waitfor "version 2 to run again" '[ -f "$T/healthy-2" ]'

# Refused: one whose bundle.info doesn't say which runtime it needs.
stage 13 good "$T/key.pem" pretend none
update 2
waitfor "version 13's refusal" '[ "$(outcome version)" = 0.1.13 ]'
[ "$(outcome result)" = refused ] || fail "version 13: $(outcome result)"
outcome reason | grep -q "doesn't say which runtime it needs" || fail "reason: $(outcome reason)"
waitfor "version 2 to run again" '[ -f "$T/healthy-2" ]'
[ ! -d "$T/home/versions/13" ] || fail "version 13 was kept"

# Two more good ones: the newest and the one before it are kept, older ones go.
stage 8 good
update 2
waitfor "version 8 to start" '[ -f "$T/healthy-8" ]'
waitfor "version 8's outcome" '[ "$(outcome version)" = 0.1.8 ] && [ "$(outcome result)" = installed ]'
stage 9 good
update 8
waitfor "version 9 to start" '[ -f "$T/healthy-9" ]'
waitfor "version 9's outcome" '[ "$(outcome version)" = 0.1.9 ] && [ "$(outcome result)" = installed ]'
kept=$(ls "$T/home/versions" | tr '\n' ' ')
[ "$kept" = "8 9 " ] || fail "kept $kept, not 8 and 9"

# A version runs from its own unpacked copy, never from the data folder.
[ -f "$T/run/current/app.sh" ] || fail "version 9 isn't running from $T/run/current"
[ ! -e "$T/home/versions/9/app.sh" ] || fail "version 9 was kept unpacked"

# A stop is passed on: the app stops, and so does the launcher.
stop_launcher() {
    kill -TERM "$launcher_pid"
    n=0
    while kill -0 "$launcher_pid" 2>/dev/null; do
        n=$((n + 1)); [ "$n" -lt "${1:-50}" ] || fail "the launcher didn't stop"; sleep 0.2
    done
    launcher_pid=
}
stop_launcher

# start [ENV…]: the launcher again (as a restart policy would), with any settings changed.
start() {
    env LAUNCHER_APP=pretend LAUNCHER_HOME="$T/home" LAUNCHER_BUNDLED="$T/bundled" LAUNCHER_COMMAND='sh app.sh' \
        LAUNCHER_HEALTH_CHECK='test -f "$TEST_DIR/healthy-$LAUNCHER_APP_CODE"' LAUNCHER_HEALTH_TIMEOUT=4 \
        LAUNCHER_PUBLIC_KEY="$T/public.pem" LAUNCHER_RUNTIME=1 "$@" $sh_under_test "$here/relaunch.sh" >> "$T/log" 2>&1 &
    launcher_pid=$!
}

# Planted in the data folder, never run: a version unpacked there (marked good, newest), and one signed with another
# key. Both are said and removed, and the newest signed one runs. And what a cut-off download or staging left goes.
version "$T/home/versions/50" 50 good
: > "$T/home/versions/50/.good"
mkdir -p "$T/home/versions/51" && version "$T/build51" 51 good && tar -czf "$T/home/versions/51/bundle.tar.gz" -C "$T/build51" . &&
    openssl dgst -sha256 -sign "$T/other.pem" "$T/home/versions/51/bundle.tar.gz" | openssl base64 -A > "$T/home/versions/51/bundle.sig" &&
    : > "$T/home/versions/51/.good"
: > "$T/home/.download.123.tar.gz"
mkdir -p "$T/home/.staging.456"
rm -f "$T/healthy-9"
start
waitfor "version 9 to run, not what was planted" '[ -f "$T/healthy-9" ]'
[ ! -f "$T/healthy-50" ] && [ ! -f "$T/healthy-51" ] || fail "a planted version ran"
[ ! -d "$T/home/versions/50" ] && [ ! -d "$T/home/versions/51" ] || fail "a planted version was kept"
grep -q "versions/50 was removed" "$T/log" || fail "the planted 50 wasn't said"
grep -q "versions/51 was removed: its signature" "$T/log" || fail "the planted 51 wasn't said"
[ ! -e "$T/home/.download.123.tar.gz" ] && [ ! -e "$T/home/.staging.456" ] || fail "leftovers weren't tidied"
stop_launcher

# A stop while a bundle is being taken in (its check slowed down): the launcher ends without starting the app.
mkdir -p "$T/slow"
printf '#!/bin/sh\ncase "$1" in dgst) sleep 2 ;; esac\nexec %s "$@"\n' "$(command -v openssl)" > "$T/slow/openssl"
chmod +x "$T/slow/openssl"
stage 10 good
rm -f "$T/healthy-9" "$T/healthy-10"
start PATH="$T/slow:$PATH"
sleep 0.5
stop_launcher 30
sleep 1
[ ! -f "$T/healthy-9" ] && [ ! -f "$T/healthy-10" ] || fail "the app started after the stop"
grep -q "stopped before pretend started" "$T/log" || fail "the stop wasn't said"

# A stop after the version is chosen, as its name is read for the log (sed slowed down there, and saying when it's
# in it): the last moment before the app would start. The app still never starts.
cat > "$T/slow/sed" <<EOF
#!/bin/sh
case "\$*" in *'^version='*) : > "$T/reading-version"; sleep 2 ;; esac
exec $(command -v sed) "\$@"
EOF
chmod +x "$T/slow/sed"
rm -f "$T/healthy-9" "$T/healthy-10" "$T/reading-version"
before=$(wc -l < "$T/log")
start PATH="$T/slow:$PATH"
waitfor "the launcher to read the chosen version's name" '[ -f "$T/reading-version" ]'
stop_launcher 40
sleep 1
[ ! -f "$T/healthy-9" ] && [ ! -f "$T/healthy-10" ] || fail "the app started after a stop once its version was chosen"
tail -n "+$((before + 1))" "$T/log" | grep -q "stopped before pretend started" ||
    fail "the stop once its version was chosen didn't end the launcher before the app started"
rm -f "$T/slow/sed" "$T/reading-version"

# A health check that hangs counts against the trial: one taking 5 s, with 4 s to be healthy, ends it after one try.
rm -rf "$T/home/versions/10"
stage 11 never
began=$(date +%s)
start LAUNCHER_HEALTH_CHECK='sleep 5; false'
waitfor "going back from version 11" '[ "$(outcome version)" = 0.1.11 ] && [ "$(outcome result)" = rolled-back ]'
took=$(($(date +%s) - began))
[ "$took" -lt 12 ] || fail "the trial took $took s with a 4 s timeout"
stop_launcher

# An unreadable key: nothing can be checked, so what it was installed with runs, a staged bundle is refused, and nothing
# kept is removed for it (the kept versions are tried again once the key reads).
stage 14 good
rm -f "$T/healthy-1" "$T/healthy-9"
before=$(wc -l < "$T/log")
start LAUNCHER_PUBLIC_KEY="$T/missing.pem"
waitfor "the bundled version to run" '[ -f "$T/healthy-1" ]'
[ "$(outcome result)" = refused ] || fail "the staged bundle: $(outcome result)"
outcome reason | grep -q "the key it's checked with can't be read" || fail "reason: $(outcome reason)"
[ -f "$T/home/versions/9/bundle.tar.gz" ] && [ -f "$T/home/versions/8/bundle.tar.gz" ] || fail "a kept version was removed for an unreadable key"
tail -n "+$((before + 1))" "$T/log" | grep -q "versions/9 can't be checked now" || fail "the unchecked version 9 wasn't said"
tail -n "+$((before + 1))" "$T/log" | grep -q "was removed" && fail "a version was removed for an unreadable key"
stop_launcher
# With the key back, version 9 runs again.
start
waitfor "version 9 to run with the key back" '[ -f "$T/healthy-9" ]'
stop_launcher

# No room to check a kept version (a full disk, a small tmpfs): a cp or a tar that fails, through no fault of the
# bundle. Nothing kept is removed; what it was installed with runs.
mkdir -p "$T/fail-cp" "$T/fail-tar"
cat > "$T/fail-cp/cp" <<EOF
#!/bin/sh
case "\$1" in */versions/*) echo "cp: No space left on device" >&2; exit 1 ;; esac
exec $(command -v cp) "\$@"
EOF
cat > "$T/fail-tar/tar" <<'EOF'
#!/bin/sh
echo "tar: No space left on device" >&2
exit 2
EOF
chmod +x "$T/fail-cp/cp" "$T/fail-tar/tar"
for shim in fail-cp fail-tar; do
    rm -f "$T/healthy-1" "$T/healthy-9"
    before=$(wc -l < "$T/log")
    start PATH="$T/$shim:$PATH"
    waitfor "the bundled version to run with $shim" '[ -f "$T/healthy-1" ]'
    [ -f "$T/home/versions/9/bundle.tar.gz" ] && [ -f "$T/home/versions/8/bundle.tar.gz" ] || fail "a kept version was removed with $shim"
    tail -n "+$((before + 1))" "$T/log" | grep -q "versions/9 can't be checked now" || fail "the unchecked version 9 wasn't said with $shim"
    tail -n "+$((before + 1))" "$T/log" | grep -q "was removed" && fail "a version was removed with $shim"
    stop_launcher
done

# A stop once the app has stopped for an update, while the bundle is taken in (its check slowed down): the launcher
# ends as stopped (143), not with the app's own 0, so an on-failure restart policy starts it again.
rm -f "$T/healthy-9"
start PATH="$T/slow:$PATH"
waitfor "version 9 to run" '[ -f "$T/healthy-9" ]'
stage 15 good
before=$(wc -l < "$T/log")
update 9
waitfor "the launcher to see the update" 'tail -n "+$((before + 1))" "$T/log" | grep -q "stopped with an update staged"'
kill -TERM "$launcher_pid"
set +e
wait "$launcher_pid"
code=$?
set -e
launcher_pid=
[ "$code" = 143 ] || fail "stopped while taking in an update, the launcher ended with $code, not 143"
[ ! -f "$T/healthy-15" ] || fail "version 15 started after the stop"
rm -rf "$T/home/versions/15"

# Stopping without an update staged: the launcher stops with the app's code, for the restart policy.
rm -rf "$T/home/versions/9" "$T/home/versions/8"
version "$T/crashing" 1 crash
set +e
LAUNCHER_APP=pretend LAUNCHER_HOME="$T/home" LAUNCHER_BUNDLED="$T/crashing" LAUNCHER_COMMAND='sh app.sh' \
    LAUNCHER_HEALTH_CHECK='false' LAUNCHER_PUBLIC_KEY="$T/public.pem" LAUNCHER_RUNTIME=1 \
    $sh_under_test "$here/relaunch.sh" >> "$T/log" 2>&1
code=$?
set -e
[ "$code" = 3 ] || fail "the launcher stopped with $code, not the app's 3"

echo "relaunch-test: all passed"
