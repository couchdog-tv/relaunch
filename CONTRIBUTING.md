# Contributing

relaunch is maintained for the needs of [Couchdog](https://couchdog.tv) and its connectors, which run on it. It's
public and MIT-licensed so anyone can use it, read it, or copy it, but its direction follows what those apps need.

- **Bug reports are welcome**: open an issue saying what you ran (relaunch's version, `relaunch.sh` or `relaunch.jar`,
  the shell or Java, the platform), what you expected, and what the launcher printed. A security problem (a way to run
  something the key didn't sign, say) goes through GitHub's private vulnerability reporting instead of an issue.
- **Pull requests** for bugs are welcome too; for anything larger, open an issue first, as a feature that Couchdog
  doesn't need may not be taken.
- **The contract stays**: the `LAUNCHER_*` settings, the bundle format, the folders in `LAUNCHER_HOME`, `outcome` and
  `.good` are what apps depend on. A change to them is a new `LAUNCHER_VERSION`, and rare.
- **Both launchers, one behaviour**: a change to what the launcher does is made in `relaunch.sh` and the Kotlin
  launcher alike, with a test in each (`test/relaunch-test.sh`, `src/test/`). Tests: `sh test/relaunch-test.sh` (also
  under `dash` and `busybox ash`, with `TEST_SH`), and `./gradlew check`.
