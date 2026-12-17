# App build matrix

`.github/workflows/app-build.yml` builds the existing `a-Shell-noPython`, `a-Shell-mini` and `a-Shell` targets for generic iOS and iOS Simulator. All device builds use arm64. The noPython and mini Simulator builds use arm64 and x86_64 in the same app. The full Simulator build uses arm64 only because the pinned Node framework has no x86_64 Simulator slice. The build step checks compile, link and architecture without signing, installing or running the app. Use a `ci/app-build-*` branch for a fork run without updating its default branch. CI defaults to `macos-26-intel`; a manual dispatch can set `runner` to `macos-26` to use an Arm64 host instead. This does not change the app architectures.

Use Xcode 26.6 and uv from a clean, dedicated checkout:

```sh
uv run ci/build-app.py build a-Shell-noPython device
uv run ci/build-app.py build a-Shell-noPython simulator
uv run ci/build-app.py build a-Shell-mini device
uv run ci/build-app.py build a-Shell-mini simulator
uv run ci/build-app.py build a-Shell device
uv run ci/build-app.py build a-Shell simulator
```

Use `prepare` instead of `build` to verify and install the inputs without compiling. Add `--dry-run` to list the selected installation paths without downloading or replacing files. Repeated runs verify cached archives and replace only outputs the script previously installed. If preparation stops partway through, fix the error and rerun the same command. Run only one build or prepare at a time in each checkout. Do not use a checkout populated by `downloadFrameworks.sh` or another framework installation. The script leaves `project.pbxproj` unchanged. The build produces apps under `.build/app/`, and the job summary lists each unavailable framework path, including inputs of dependent targets. The workflow also attaches the same summary as a text artifact.

## Download a Simulator app

On an Apple silicon Mac, download a `*-simulator.zip` from the pull request's App build run and unzip it. Boot an iOS simulator, then install the extracted `.app`:

```sh
xcrun simctl install booted "/path/to/a-Shell-mini.app"
```

Use the simulator's UDID instead of `booted` if multiple simulators are running. The downloads are available for 3 days. CI signs and packages an arm64-only copy; the universal noPython and mini build checks still run as before. The ZIPs are for Simulator, not physical iOS devices.

## Update an input

`xcfs/frameworks.json` owns the pins. `releases` contains the published SwiftPM ZIPs and their SHA-256 digests. `artifacts` groups exact `.xcframework.zip` members by fork Actions archive; each record pins the archive URL, SHA-256, producer run attempt and source revision. A release is preferred if it contains the required architecture set. Simulator inputs must still be universal except for Node in the full app. The resolver tries the pinned fork artifact if the release lacks a compatible slice; a checksum failure never falls back. Compatibility is checked against both the xcframework's `Info.plist` and its Mach-O architectures. For the app's second Python interpreter, the build driver stages `pythonA.framework` and the `PythonA*` extensions from the same pinned inputs, with separate bundle and Mach-O identities.

Full uses the pip wheel from CPython's `ensurepip` and the same four Python launchers as Mini. The build installs IPython and its dependencies from [ci/ipython.txt](ipython.txt) into the app. It verifies the hashes and rejects wheels with native extensions. To test a release build, run `pip --version` and `ipython --version` in a tmux pane before installing any user packages. A copy in `~/Library` can hide a missing bundled command.

Fill in a pending input by adding the exact artifact member to its producer archive's `frameworks` map. For a new producer run, verify the outer archive digest and audit the inner ZIP and its binaries before changing a pin. Actions archives expire; replace an unavailable archive with a verified upstream release when published or with a new qualified artifact pinned to its exact run attempt. `extra` lists link inputs specified through build settings rather than file references. `resources` lists non-framework runtime files supplied by the same producer archives. A resource layer without `member` uses the pinned archive itself, such as the Neovim runtime release ZIP; that record is a release asset, so it pins no run attempt or source revision.

After changing a release pin, regenerate and check the existing release-only SwiftPM package:

```sh
uv run ci/build-app.py package > xcfs/Package.swift
uv run ci/build-app.py package --check
```

Each archive download has one retry window shared by all dependent paths. The summary names the archive and lists those paths together. If nightly.link still returns HTTP 5xx after curl retries an artifact URL, the driver uses an authenticated `gh` installation to request the same repository and artifact ID from GitHub. That request uses at most 90 seconds of the remaining five-minute budget. Both routes require the original SHA-256 before caching the ZIP.

If the pinned nightly.link route is slow and you have an authorized GitHub session, download the same archive with `gh api repos/OWNER/REPO/actions/artifacts/ID/zip > archive.zip`, verify its SHA-256 against the manifest, then copy it into `.build/app-frameworks/archives/<sha256>.zip` from the same checkout. Do not seed the cache if the digest does not match.

Run `bash tests/app-frameworks.sh` to check the staging CLI's retry arguments, shared failures, checksum handling, universal Simulator fallback, rerun and second-interpreter packaging without network downloads.
