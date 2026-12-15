# relaunch

[![CI](https://github.com/couchdog-tv/relaunch/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/couchdog-tv/relaunch/actions/workflows/ci.yml)
[![Latest release](https://img.shields.io/github/v/release/couchdog-tv/relaunch?display_name=tag)](https://github.com/couchdog-tv/relaunch/releases/latest)

A small launcher that lets a self-hosted app **update itself, and go back by itself** when an update turns out bad.

It runs the newest good version of your app:

- When the app has downloaded a new release, it hands the launcher a signed **bundle** and stops.
- The launcher checks the signature and runs the new version **on trial**.
- If that version doesn't become healthy in time, the launcher removes it and runs the one before.

Nothing needs a container socket, a recreated container, root, or a package manager: it works the same in Docker,
Podman (rootless too), on a NAS, under systemd, and as a Windows service.

There are two launchers to one contract:

| | What it is | Runs on |
|---|---|---|
| `relaunch.sh` | one POSIX shell file | Linux and other Unix: a container's entrypoint, or a systemd unit |
| `relaunch.jar` | the same launcher in Kotlin, one jar | Windows (under a service wrapper such as WinSW), on Java 17 or newer |

relaunch was written for [Couchdog](https://couchdog.tv)'s server and its connectors, which update themselves with it;
nothing in it is theirs. MIT.

**Install** `relaunch.sh`, checked against the release's `SHA256SUMS`:

```sh
curl -fsSLO https://github.com/couchdog-tv/relaunch/releases/download/v1.0.0/relaunch.sh && curl -fsSL https://github.com/couchdog-tv/relaunch/releases/download/v1.0.0/SHA256SUMS | grep ' relaunch.sh$' | sha256sum -c -
```

- [Quick start](#quick-start)
- [When to use it](#when-to-use-it)
- [How it works](#how-it-works)
- [The app bundle](#the-app-bundle)
- [Settings](#settings)
- [What the launcher does](#what-the-launcher-does)
- [The app's side](#the-apps-side): check, verify, stage, stop; `LAUNCHER_ON_TRIAL`
- [The runtime number](#the-runtime-number)
- [On Linux](#on-linux): an image, a systemd unit
- [On Windows](#on-windows): WinSW, the stop through stdin, the lock, leftovers
- [The trust model](#the-trust-model)
- [Versions](#versions), [Taking it into an app](#taking-it-into-an-app), [Developing](#developing)

## Quick start

About five minutes on Linux with Docker (or Podman: `alias docker=podman`). You'll build an image whose app updates
itself to a new signed version, then see a broken version rolled back.

**1. A folder, the launcher and a key pair.** The private half signs your releases; only the public half goes in the
image.

```sh
mkdir relaunch-demo && cd relaunch-demo
curl -fsSLO https://github.com/couchdog-tv/relaunch/releases/download/v1.0.0/relaunch.sh && curl -fsSL https://github.com/couchdog-tv/relaunch/releases/download/v1.0.0/SHA256SUMS | grep ' relaunch.sh$' | sha256sum -c -
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out update-key.pem
openssl pkey -in update-key.pem -pubout -out update-key.pub.pem
```

**2. The app.** A tiny one, in shell:

- It answers on port 8080 with its `bundle.info`, which is its health route.
- It updates itself when a bundle is put in `/data/inbox`. A real app would download the bundle from its own update
  list; here you hand it in.
- To update, it does what every app under relaunch does: **verify, stage, stop**.

```sh
mkdir app
printf 'name=demo\ncode=1\nversion=0.1\nminRuntime=1\n' > app/bundle.info
cat > app/app.sh <<'EOF'
#!/bin/sh
# Answers on :8080 with its bundle.info (its health route), and updates itself from what's put in /data/inbox.
mkdir -p www && cp bundle.info www/health
httpd -f -p 8080 -h www &
server=$!
trap 'kill $server; exit 0' TERM INT
inbox=/data/inbox
while sleep 2; do
    [ -f "$inbox/bundle.tar.gz" ] && [ -f "$inbox/bundle.sig" ] || continue
    # Verify: the signature, as the launcher will. A real app also checks the bundle's size, sha256 and bundle.info
    # against its update list, so it can say in its own words what's wrong.
    if ! openssl base64 -d -A -in "$inbox/bundle.sig" -out /tmp/bundle.sig.bin ||
        ! openssl dgst -sha256 -verify "$LAUNCHER_PUBLIC_KEY" -signature /tmp/bundle.sig.bin "$inbox/bundle.tar.gz"; then
        echo "app: that bundle isn't signed with our key" >&2
        rm -rf "$inbox"
        continue
    fi
    # Stage: a folder made whole, then renamed to staged in one step.
    staging="$LAUNCHER_HOME/.staging.$$"
    mkdir -p "$staging" && mv "$inbox/bundle.tar.gz" "$inbox/bundle.sig" "$staging/" && rm -rf "$inbox" &&
        mv "$staging" "$LAUNCHER_HOME/staged"
    # Stop: the launcher takes it from here.
    kill "$server"
    exit 0
done
EOF
```

**3. The image.** The launcher is the entrypoint, behind `tini`. The health check passes only when the answer names
the code of the version on trial.

```sh
cat > Dockerfile <<'EOF'
FROM alpine:3.20
RUN apk add --no-cache busybox-extras openssl tini
COPY app/ /app/
COPY relaunch.sh /usr/local/bin/relaunch
COPY update-key.pub.pem /etc/demo/update-key.pem
ENV LAUNCHER_APP=demo LAUNCHER_RUNTIME=1 LAUNCHER_HOME=/data/launcher LAUNCHER_BUNDLED=/app \
    LAUNCHER_PUBLIC_KEY=/etc/demo/update-key.pem LAUNCHER_COMMAND="sh app.sh" \
    LAUNCHER_HEALTH_TIMEOUT=30 \
    LAUNCHER_HEALTH_CHECK='wget -q -T 5 -O - http://127.0.0.1:8080/health | grep -qx "code=$LAUNCHER_APP_CODE"'
ENTRYPOINT ["tini", "--", "sh", "/usr/local/bin/relaunch"]
EOF
docker build -t relaunch-demo .
docker run -d --name relaunch-demo -v relaunch-demo-data:/data relaunch-demo
```

**4. A release: a signed bundle.** Version 0.2, with `bundle.info` first in the tar:

```sh
mkdir v2 && cp app/app.sh v2/
printf 'name=demo\ncode=2\nversion=0.2\nminRuntime=1\n' > v2/bundle.info
tar -czf bundle.tar.gz -C v2 bundle.info app.sh
openssl dgst -sha256 -sign update-key.pem bundle.tar.gz | openssl base64 -A > bundle.sig
```

**5. Hand it to the app, and watch it update.** The launcher takes the bundle in, runs 0.2 on trial, and marks it good
once healthy.

```sh
docker exec relaunch-demo mkdir -p /data/incoming
docker cp bundle.tar.gz relaunch-demo:/data/incoming/
docker cp bundle.sig relaunch-demo:/data/incoming/
docker exec relaunch-demo mv /data/incoming /data/inbox
until docker exec relaunch-demo grep -qx result=installed /data/launcher/outcome 2>/dev/null; do sleep 2; done
docker exec relaunch-demo cat /data/launcher/outcome
docker logs relaunch-demo
```

**6. A bad release goes back by itself.** Version 0.3 stops at once, so it never becomes healthy: the launcher removes
it and runs 0.2 again.

```sh
mkdir v3 && printf 'exit 1\n' > v3/app.sh
printf 'name=demo\ncode=3\nversion=0.3\nminRuntime=1\n' > v3/bundle.info
tar -czf bundle.tar.gz -C v3 bundle.info app.sh
openssl dgst -sha256 -sign update-key.pem bundle.tar.gz | openssl base64 -A > bundle.sig
docker exec relaunch-demo mkdir -p /data/incoming
docker cp bundle.tar.gz relaunch-demo:/data/incoming/
docker cp bundle.sig relaunch-demo:/data/incoming/
docker exec relaunch-demo mv /data/incoming /data/inbox
until docker exec relaunch-demo grep -qx result=rolled-back /data/launcher/outcome 2>/dev/null; do sleep 2; done
docker exec relaunch-demo cat /data/launcher/outcome
```

Version 0.3 is never handed in again, so 0.2 keeps running from here. To clean up:
`docker rm -f relaunch-demo && docker volume rm relaunch-demo-data`.

**On Windows**, the same app runs under `relaunch.jar` as a service: see [On Windows](#on-windows) for the WinSW
service, the HTTP health check, and how the launcher asks the app to stop through its standard input.

## When to use it

Use it when you ship a server people run themselves, you want it to update without their help, and a bad release
must never leave them with an app that doesn't start. It fits best when:

- the app can tell when it's healthy (an HTTP health route is enough);
- the app decides **when** to update (at night, when nothing is in use, when its user asks): relaunch only decides
  **what** runs;
- the runtime under the app (the image, or the installed Java) changes rarely, and the app itself often.

What it isn't:

- **Not a package manager**, and it doesn't update the runtime: a change to the image or the installer still reaches
  people the usual way.
- **Not a downloader**: that's the app's job, so the app can say what it's doing in its own words.

## How it works

- The **runtime** is what the app runs on: the container image (or the machine's packages), or on Windows what the
  installer put in Program Files. It holds the launcher, the public key, and the version the app was installed with.
  It has a number, `LAUNCHER_RUNTIME`.
- Each release of the app publishes a signed **app bundle**: a `.tar.gz` of the app with a `bundle.info` in it.
- The **app** reads its own update list, downloads the newest bundle, checks it, and when it's time, **stages** it in
  the launcher's folder and **stops**.
- The **launcher** checks the staged bundle again, keeps it, unpacks it, and runs it **on trial**:
  - if it doesn't become healthy within the time allowed, it's stopped, removed, and the version before runs again
    (**going back**);
  - once healthy, it's marked **good**.
- What came of it is written to a file, `outcome`, for the app to read and tell.

```mermaid
flowchart LR
    bundle["Signed bundle<br/>(the app downloads and verifies it)"]
    staged["staged/"]
    kept["versions/#lt;code#gt;/<br/>kept, signed"]
    refused["Refused<br/>(outcome: refused)"]
    trial["On trial<br/>LAUNCHER_ON_TRIAL=true"]
    good["Good<br/>.good written, older versions pruned<br/>(outcome: installed)"]
    back["Rolled back<br/>removed; the version before runs<br/>(outcome: rolled-back)"]

    bundle -->|"the app stages it and stops"| staged
    staged -->|"signature and bundle.info check out"| kept
    staged -->|"they don't"| refused
    kept -->|"the newest that checks out runs"| trial
    trial -->|"healthy in time"| good
    trial -->|"stops, or isn't healthy in time"| back
```

## The app bundle

A gzipped tar, unpacked as the version's folder, with **`bundle.info`** in it, best first (so it can be read without
unpacking the rest):

```
name=example
code=15
version=1.5.0
minRuntime=1
```

| Key | What it is |
|---|---|
| `name` | the app's name: a launcher runs only its own app's bundles |
| `code` | the version's code, an integer that only grows: newest wins |
| `version` | the version as people read it |
| `minRuntime` | the oldest runtime it runs on ([The runtime number](#the-runtime-number)); a bundle that doesn't say is refused |

- **The format**: `key=value` lines; the first of each key counts.
- **More than one platform**: an app may add a runtime key per platform (`minWindowsRuntime=1`) and point each launcher
  at its own (`LAUNCHER_RUNTIME_KEY`, below), so one bundle serves both and each runtime keeps its own number.
- **The rest is the app's**: everything else in the bundle. Only regular files and folders: a link, a device, or a name
  that leads out of the folder is refused.

**Its signature**: RSA, PKCS #1 v1.5 over SHA-256 of the `.tar.gz`'s bytes, base64 on one line, as `bundle.sig`:

```sh
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out update-key.pem    # once; a secret of the release workflow
openssl pkey -in update-key.pem -pubout -out update-key.pub.pem                       # the public half, in the runtime
openssl dgst -sha256 -sign update-key.pem bundle.tar.gz | openssl base64 -A > bundle.sig   # each release
openssl base64 -d -A -in bundle.sig -out bundle.sig.bin                               # check it, as the launcher does
openssl dgst -sha256 -verify update-key.pub.pem -signature bundle.sig.bin bundle.tar.gz
```

- **Sign in the release workflow**, from a secret only it can read (a protected environment), and check the signature
  against the public half before publishing.
- **The host the bundle is downloaded from never has the key.**
- **An image built from source** says its real `code` in its own `bundle.info` (the release's with the same source), or
  a version it updated itself to will always outrank it.

## Settings

In the launcher's environment (the image's `ENV`, the systemd unit's `Environment=`, the service's `<env>`):

| Setting | What it is | `.sh` | `.jar` |
|---|---|---|---|
| `LAUNCHER_APP` | the app's name, as `bundle.info` says it | needed | needed |
| `LAUNCHER_HOME` | a folder it may write that outlives restarts (in the app's data) | needed | needed |
| `LAUNCHER_RUN` | where the version that runs is unpacked, rebuilt at each start | default `$TMPDIR/relaunch-<app>` | default `$LAUNCHER_HOME\run` |
| `LAUNCHER_BUNDLED` | the folder of the version it was installed with, with its own `bundle.info` | needed | needed |
| `LAUNCHER_COMMAND` | how to start a version: run by `sh` in its folder, `exec`'d so it gets signals | needed | (its arguments instead) |
| `LAUNCHER_HEALTH_CHECK` | a command, run by `sh` in the version's folder, that succeeds once the app is healthy | needed | (`LAUNCHER_HEALTH_URL`) |
| `LAUNCHER_HEALTH_URL` | healthy once a GET answers 2xx within 5 s; `${NAME:-default}` expanded | | needed |
| `LAUNCHER_HEALTH_CODE_FIELD` | with it, healthy only once the answer's JSON names the trial version's code in this field | | optional |
| `LAUNCHER_ENV_FILE` | a `NAME=value` file `${NAME}` in the URL is also read from (the app's own settings file) | | optional |
| `LAUNCHER_HEALTH_TIMEOUT` | seconds a version on trial has to become healthy, from its start | default 180 | default 180 |
| `LAUNCHER_PUBLIC_KEY` | the PEM of the public key bundles are signed with | needed | needed |
| `LAUNCHER_RUNTIME` | this runtime's number | default 0 | default 0 |
| `LAUNCHER_RUNTIME_KEY` | the `bundle.info` key naming the runtime a bundle needs | (`minRuntime`) | default `minRuntime` |
| `LAUNCHER_RELEASES` | the app's update list, passed on to it; the launcher never reads it | optional | (passed on as is) |

**The app gets** its environment as the launcher has it, and:

| Variable | What it says |
|---|---|
| `LAUNCHER_VERSION` | the contract's number, `1` ([Versions](#versions)) |
| `LAUNCHER_APP_DIR` | the folder of the version running |
| `LAUNCHER_APP_CODE` | its `code` |
| `LAUNCHER_ON_TRIAL` | `true` while this version hasn't been healthy here yet, else `false` |
| `LAUNCHER_STOP` | `.jar` only: `stdin`, the way it will ask the app to stop ([On Windows](#on-windows)) |

## What the launcher does

Each time it starts, and each time the app stops with a bundle staged:

1. **Tidies up** what a stop or a power cut left half done: `$LAUNCHER_HOME/.download.*` and `.staging.*`, and its
   own unfinished take-ins in `versions/`.
2. **Takes in a staged bundle** (`$LAUNCHER_HOME/staged/`, holding `bundle.tar.gz` and `bundle.sig`):
   - checks the signature, then `bundle.info`: this app's `name`, a `code`, and a runtime it says it needs and this
     one has;
   - keeps the copy it checked as `versions/<code>/` (the bundle and its signature only, never unpacked there),
     renamed into place whole;
   - tries the same code staged again afresh, and refuses anything else;
   - either way, `staged/` goes.
3. **Runs the newest version it has**: the highest `code` among the kept versions that check out (each checked again,
   [The trust model](#the-trust-model)) and `LAUNCHER_BUNDLED`. So a newer image wins over older versions it updated
   itself to.
   - A kept version that no longer checks out is said and removed.
   - One for a newer runtime than this one is left for when a newer runtime comes.
   - One that can't be checked through no fault of its own (the public key can't be read, no room to unpack it) is
     said and left as it is. Then what it was installed with runs, and nothing kept is removed, so a wrong key path in
     a new image doesn't throw away every update.
4. **Gives a new version its trial**: a version that hasn't been healthy here yet runs with `LAUNCHER_ON_TRIAL=true`.
   - The health check runs every 2 seconds.
   - If the app stops first, or isn't healthy within `LAUNCHER_HEALTH_TIMEOUT` seconds of its start (the checks' own
     time included: a check that hangs doesn't stretch the trial), it's stopped, removed, and the next newest runs.
   - Once healthy it's marked good (`versions/<code>/.good`), and only it and the newest good version before it are
     kept.
   - A good version that stops later is restarted like any app, never gone back from.
5. **Writes what came of a bundle** to `$LAUNCHER_HOME/outcome`, replaced whole:

   ```
   result=rolled-back
   version=1.6.0
   from=1.5.0
   reason=it wasn't healthy within 180 seconds
   at=1765800000
   ```

   - `result`: `installed`, `rolled-back` or `refused`;
   - `version`: the bundle's version (empty when it was refused before it was unpacked);
   - `from`: what ran before it (for `rolled-back`, what runs now);
   - `reason`: in words;
   - `at`: in seconds since 1970.

6. **When the app stops**:
   - with a bundle staged, back to 1, whatever its exit code (a crash too);
   - otherwise the launcher stops too, with the app's exit code, so the container's restart policy, systemd's
     `Restart=`, or the service's recovery starts it again;
   - a stop the launcher is sent is passed on to the app. One that comes before the app runs (at the first start, or
     between the app stopping for an update and the next version starting) ends the launcher there, without starting
     it, with exit code 143.

If `LAUNCHER_HOME` can't be written, it runs what it was installed with, and takes no updates.

**The names it owns in `LAUNCHER_HOME`**:

- `versions/`, `staged/`, `outcome` (and `outcome.tmp`), `launcher.lock` and `run/` (the jar's);
- anything named `.download.*` or `.staging.*`, which it deletes at every start.

Everything else there is the app's, and a later launcher never takes it. A download that must survive a restart goes
under another name.

**The health check** (`.sh`) is run by `sh` with `eval`, in the version's folder, with the app's environment.

- **It must end by itself**: `curl -fsS -o /dev/null --max-time 5 http://127.0.0.1:8080/health`.
- **Make it answer only for this app**: with something else on the port, a check that any 2xx passes would prove a
  version that never started.
- The jar's `LAUNCHER_HEALTH_CODE_FIELD` closes that: the answer must say the trial version's own code
  (`{"versionCode":15}` with `versionCode`). With the shell launcher, write the check to do the same:

```sh
LAUNCHER_HEALTH_CHECK='curl -fsS --max-time 5 http://127.0.0.1:8080/health | grep -Eq "\"versionCode\": *$LAUNCHER_APP_CODE[,}]"'
```

## The app's side

relaunch decides what runs; the app decides when to update, and does the downloading. Four steps: **check, verify,
stage, stop**.

**1. Check.** Read the update list (wherever the app publishes it; `LAUNCHER_RELEASES` is a handy place to say where).

- Nothing newer than `LAUNCHER_APP_CODE`: nothing to do.
- Without `LAUNCHER_APP_DIR`, the app isn't under the launcher, and updates some other way, or not at all.
- A release whose runtime (`minRuntime`) is above `LAUNCHER_RUNTIME`: don't update; tell whoever runs it to take the
  newest image or installer ([The runtime number](#the-runtime-number)).

**2. Download and verify.**

- **Download** to a file of its own in `LAUNCHER_HOME`, and refuse more bytes than the list's size.
  - A name starting `.download.` is deleted at the launcher's next start, which suits a download started and finished
    in one run.
  - One meant to survive a restart (resumed with `Range`) goes under another name, best named by the release's sha256
    so a changed release starts afresh.
- **Check it** before staging, so the app can say why in its own words:
  - size and sha256 as the list says;
  - the signature, with `LAUNCHER_PUBLIC_KEY`;
  - its `bundle.info` (read from the tar): this app's `name`, the `code` the list names, newer than the running one.
    A signature alone says who built it, not which release it is: an older bundle, genuinely signed, offered as the
    newest, is refused here.
- **A bundle that fails these** isn't downloaded again until the list names another. A failure of the machine's own (a
  full disk) is tried again later: it isn't the release's fault.

**3. Stage.** When it's time to switch:

- Read the list again, and switch only if the bundle is still the newest, newer than this version, for this runtime.
- Note which release it's switching to (its code and version) in a file of its own: if the launcher refuses the bundle
  before unpacking it, `outcome` has no `version=`.
- Make a folder named `.staging.<anything>` in `LAUNCHER_HOME` holding `bundle.tar.gz` and `bundle.sig`, then rename it
  to `staged` in one step (one staged before and never taken in is replaced).

**4. Stop**, cleanly, with any exit code. The launcher does the rest.

**Coming back**, read `outcome`:

- a `rolled-back` or `refused` for the release it staged (its `at=` after the staging) is the problem to tell its user,
  until a newer release is out;
- `installed` means it's running it now.

**`LAUNCHER_ON_TRIAL`**: a version on trial runs in full before anything has said it's healthy, so whatever it does at
startup happens before the launcher may go back from it.

- While `LAUNCHER_ON_TRIAL=true`, **make no change an older version can't read**.
- A one-way data migration waits until `$LAUNCHER_HOME/versions/$LAUNCHER_APP_CODE/.good` exists (the launcher writes
  it the moment the health check passes; its name and place are part of the contract), or is made so the version
  before still reads it.

## The runtime number

`LAUNCHER_RUNTIME` is the runtime's number; each bundle says the oldest it runs on (`minRuntime`, or the key
`LAUNCHER_RUNTIME_KEY` names). A bundle for a newer runtime is never run, and one already kept is left for when a newer
runtime comes.

- **Raise it** when the runtime changes in a way a release needs (a new system package, a newer Java, a module the
  app's jar now uses, a new setting), and raise the releases' `minRuntime` with it. People on an older runtime then
  stay on the last release it runs until they take the new image or installer, and the app tells them so.
- **A runtime only adds.** A newer runtime must still run every bundle before it that could still be kept: its number
  goes up when something is added, never when something an older bundle uses is removed or changed. A change like that
  is a new app name, or a new key.
- **One number per platform** where the runtimes differ (the image and a Windows installer): a change to one then never
  asks the other's users for a new install.
- **Check it in the build**: where the runtime is one you make (a `jlink`ed Java), have each release's build check the
  app needs nothing the runtime lacks (`jdeps --print-module-deps` against the runtime's module list, the Java version
  it's built for), so a release that needs more fails to build until the runtime is raised.
- **The launcher is part of the runtime**, never of a bundle: it's what checks the bundles. A newer relaunch reaches
  people with a new image or installer.

## On Linux

`relaunch.sh` needs a POSIX `sh`, `openssl`, `tar` with `gzip`, `sed`, `grep`, `head`, `sort`, `cp` and `date`; it's
tested under `dash` and BusyBox `ash`.

**Its file must keep LF line endings** (`*.sh text eol=lf` in `.gitattributes`): with CRLF it dies at once
(`set: Illegal option -`), which a Windows checkout would give it.

**In an image**, as the entrypoint behind an init that reaps (`tini`, or `docker run --init`):

```dockerfile
FROM eclipse-temurin:21-jre
RUN apt-get update && apt-get install -y --no-install-recommends curl openssl tini && rm -rf /var/lib/apt/lists/*
# The version it's installed with: the bundle, unpacked, with its bundle.info.
COPY app/ /app/
COPY relaunch.sh /usr/local/bin/relaunch
COPY update-key.pub.pem /etc/example/update-key.pem
ENV LAUNCHER_RUNTIME=1 LAUNCHER_APP=example LAUNCHER_HOME=/data/launcher LAUNCHER_BUNDLED=/app \
    LAUNCHER_PUBLIC_KEY=/etc/example/update-key.pem LAUNCHER_COMMAND="java -jar example.jar" \
    LAUNCHER_HEALTH_CHECK="curl -fsS -o /dev/null --max-time 5 http://127.0.0.1:8080/health"
ENTRYPOINT ["tini", "--", "sh", "/usr/local/bin/relaunch"]
```

`/data` is the app's volume. `LAUNCHER_RUN` defaults to the container's `/tmp`, outside the volume.

**Under systemd**, installed on the machine:

```ini
[Service]
Environment=LAUNCHER_APP=example LAUNCHER_HOME=/var/lib/example/launcher LAUNCHER_BUNDLED=/opt/example/app
Environment=LAUNCHER_PUBLIC_KEY=/opt/example/update-key.pem LAUNCHER_RUNTIME=1
Environment="LAUNCHER_COMMAND=java -jar example.jar"
Environment="LAUNCHER_HEALTH_CHECK=curl -fsS -o /dev/null --max-time 5 http://127.0.0.1:8080/health"
ExecStart=/bin/sh /opt/example/relaunch.sh
Restart=always
KillMode=mixed
```

## On Windows

Windows has no POSIX `sh`, and its services stop programs with Ctrl+C rather than signals, so there `relaunch.jar`
runs the app instead. It needs Java 17 or newer with the modules `java.base` and `jdk.unsupported` (for a `jlink`ed
runtime).

**What happens to a bundle is the same in both launchers**: the same steps, checks, refusals and reasons, the same
`LAUNCHER_HOME`, `outcome` and `.good`, the same trial and the same exit codes, each tested in both. There are no
differences in behaviour. What's Windows' own is how it's set up, and how it starts and stops the app:

- **The command** is its own arguments: `java -jar relaunch.jar <the app's command…>`, run in the version's folder,
  its output the launcher's.
- **The health check** is `LAUNCHER_HEALTH_URL`, healthy once a GET answers 2xx within 5 seconds.
  - `${NAME:-default}` in it is the environment's NAME, else `LAUNCHER_ENV_FILE`'s (the app's own settings file, where
    a port may be set; read with a UTF-8 byte order mark taken off, comments skipped, one pair of quotes taken off),
    else the default.
  - With `LAUNCHER_HEALTH_CODE_FIELD`, a version on trial is healthy only once the answer names its own code in that
    JSON field, so another program on the port (an old server left running, a second install) never proves it.
- **Where it unpacks**: `LAUNCHER_RUN` defaults to `$LAUNCHER_HOME\run`, as a service account usually can write nowhere
  outside its data that others can't.
  - Each start's version gets a new folder there, and the others are deleted as far as they can be: Windows can't
    delete a folder something still holds (a program the last version started, its working folder there).
  - See [The trust model](#the-trust-model) for what that costs.
- **Stopping goes through the app's standard input.** Java can't send another program a Ctrl+C on Windows, and a
  service wrapper's finding of a launcher's children can't be relied on, so the app's standard input is a pipe from
  the launcher, and the app is told so (`LAUNCHER_STOP=stdin`).
  - **An app under the jar should stop cleanly when its input ends**: read stdin on a thread of its own and shut down
    at end of file.
  - The launcher, told to stop, starts nothing more, closes the app's input, waits for it to stop (ending it at once
    only after 25 s), then ends.
  - The pipe also closes if the launcher ends any other way (killed, crashed), so no app outlives its launcher.
  - Elsewhere it also sends a TERM.
- **Backstops**: the launcher stops (asking its app first) once the process that started it (the service wrapper) has
  ended, since a crashed wrapper would otherwise leave a launcher and its app running with nothing to stop them. An app
  may do the same with its parent (the launcher): stop once that process has ended.
- **One launcher per home**: it holds `launcher.lock` in `LAUNCHER_HOME` while it runs (on Linux, the container or
  systemd already runs one at a time).
  - One started while another still holds it (a service started again while the last launcher is still ending) waits
    up to a minute, then ends with 75, a failure, for the service to try again.
  - Two would unpack, take in and tidy over each other.
- **Going back** from a version on trial ends it, and what it started, at once. Have the app write its files whole
  (write a temporary file, then rename it), so nothing is left half written.

**Under WinSW**, a service like this (paths are an example's):

```xml
<service>
  <id>Example</id>
  <name>Example</name>
  <executable>%BASE%\runtime\bin\java.exe</executable>
  <arguments>-Xmx64m -XX:+UseSerialGC -jar "%BASE%\relaunch.jar" "%BASE%\runtime\bin\java.exe" -jar example.jar</arguments>
  <workingdirectory>%BASE%</workingdirectory>

  <env name="LAUNCHER_RUNTIME" value="1"/>
  <env name="LAUNCHER_RUNTIME_KEY" value="minWindowsRuntime"/>
  <env name="LAUNCHER_APP" value="example"/>
  <env name="LAUNCHER_HOME" value="%ProgramData%\Example\app"/>
  <env name="LAUNCHER_BUNDLED" value="%BASE%\app"/>
  <env name="LAUNCHER_PUBLIC_KEY" value="%BASE%\update-key.pem"/>
  <env name="LAUNCHER_HEALTH_URL" value="http://127.0.0.1:${PORT:-8080}/health"/>
  <env name="LAUNCHER_ENV_FILE" value="%ProgramData%\Example\example.env"/>
  <env name="LAUNCHER_HEALTH_CODE_FIELD" value="versionCode"/>
  <env name="LAUNCHER_HEALTH_TIMEOUT" value="300"/>

  <onfailure action="restart" delay="5 sec"/>
  <onfailure action="restart" delay="1 min"/>
  <resetfailure>1 day</resetfailure>
  <!-- Ctrl+C to the launcher first, which asks the app to stop through its input and waits up to 25 s. -->
  <stopparentprocessfirst>true</stopparentprocessfirst>
  <stoptimeout>30 sec</stoptimeout>
</service>
```

- **`stoptimeout` at least 30 seconds**, above the launcher's own 25, so the launcher is the one to end a stuck app and
  WinSW's stop returns only once the app has stopped.
- **The install folder and the key** in Program Files (Administrators' only); `LAUNCHER_HOME` in a data folder only
  SYSTEM, Administrators and the service's account can read.
- **Leftovers**: before an installer replaces files (an update, an uninstall), stop the service, then end any process
  still running from the install's own Java (a launcher or app left by a crash would hold `java.exe` and the port).
  In PowerShell, for an install in `C:\Program Files\Example`:

  ```powershell
  Stop-Service Example
  Get-CimInstance Win32_Process -Filter "Name='java.exe'" |
      Where-Object { $_.ExecutablePath -like 'C:\Program Files\Example\runtime\*' } |
      ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
  ```

  An Inno Setup installer can run the same from `PrepareToInstall`, and before it uninstalls.

## The trust model

- **Trusted**: the runtime (the image or the install folder: the launcher, its public key, the version it was
  installed with) and whoever holds the private key.
- **Not trusted**: the host bundles are downloaded from, the network, and the data folder (`LAUNCHER_HOME`), which the
  app itself writes and others may.

What follows from that:

- **Only what a signed bundle holds ever runs**, or what the launcher was installed with.
  - Each version is kept as its signed `bundle.tar.gz` and `bundle.sig`, never unpacked in the data folder.
  - At every start the launcher reads the one to run off the data folder once, into a copy of its own, checks the
    signature on that copy, and unpacks that same copy into `LAUNCHER_RUN`, emptied first.
  - So a file written into the data folder never runs unless the key signed it, and nothing can be swapped between the
    check and the unpacking (the jar writes, checks and unpacks through one file handle nothing else may write or
    delete meanwhile).
- **A planted version is refused**: one unpacked straight into `versions/`, or signed with another key, or changed
  after it was kept, is said and removed at the next start.
- **A signature says who built it, not which release it is**: the launcher runs the newest signed version it has, so an
  older signed bundle staged by a confused app is still a genuine one. The app's own check (the code its list names) is
  what refuses an old bundle offered as new.
- **Bundles can't reach outside their folder**: links, devices and names that lead out are refused.
- **The private key** belongs to the release workflow alone. A new key is a new trust root: ship its public half in a
  new runtime.
- **On Windows, once unpacked, the running version's files can be written** by whatever can write `LAUNCHER_HOME` (the
  service's own account, and Administrators, who could change Program Files too), as `LAUNCHER_RUN` is inside it. On
  Linux the run folder is outside the data volume. So on Windows, a fault in the app that lets it write anywhere in its
  data folder reaches the version it runs, until the next start unpacks it afresh.
- **relaunch doesn't sandbox the app**: a signed version runs with all the launcher's rights.

## Versions

- **The release** (`1.0.0`): `relaunch.sh`'s second line and `relaunch.jar`'s manifest (`Implementation-Version`) say
  it, and each logs it when it starts (`relaunch 1.0.0, for example in /data/launcher`).
- **The contract** (`LAUNCHER_VERSION`, given to the app): `1`. It goes up only when what an app relies on changes (the
  settings, the bundle format, the folders, `outcome`, `.good`), which a release's notes would say. A release that only
  fixes or adds keeps it.

## Taking it into an app

Pin a release, and check what you take against its `SHA256SUMS`:

```sh
v=1.0.0
curl -fsSLO "https://github.com/couchdog-tv/relaunch/releases/download/v$v/relaunch.sh"
curl -fsSLO "https://github.com/couchdog-tv/relaunch/releases/download/v$v/SHA256SUMS"
sha256sum --check --ignore-missing SHA256SUMS
```

Or commit the file into your repository unchanged and have CI check its checksum against the pinned release's. Keep
`relaunch.sh` byte for byte: its second line says which release it is.

## Developing

```sh
sh test/relaunch-test.sh                              # the shell launcher, under sh
TEST_SH=dash dash test/relaunch-test.sh               # under dash
TEST_SH="busybox ash" busybox ash test/relaunch-test.sh
./gradlew check                                       # the Kotlin tests (on Java 17, a Gradle toolchain), and what the jar needs
./gradlew relaunchJar                                 # build/dist/relaunch.jar
```

- Both launchers keep one behaviour, each with its own test of every way a bundle can go.
- CI runs the shell test under dash and BusyBox, and the Kotlin tests on Java 17 on Windows and Linux.
- A tag `v<version>` (matching `gradle.properties` and `relaunch.sh`, `tools/check-version.sh`) publishes the release.

See [CONTRIBUTING.md](CONTRIBUTING.md).
