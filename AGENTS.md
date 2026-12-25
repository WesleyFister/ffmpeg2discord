# AGENTS.md

## Project Overview

**FFmpeg2Discord** is an offline, cross-platform (Linux & Windows) PyQt6 desktop GUI that wraps `ffmpeg`, `ffprobe`, and `jpegoptim` to compress videos, audio, and images below a target file size (default **20 MiB** in code/UI).

- **License:** AGPLv3 (`LICENSE.md`)
- **Primary development:** Private GitLab server with CI-built Linux AppImage and Windows `--onedir` releases published to both GitLab and GitHub Releases.
- **Python target:** `py314` in `pyproject.toml` (CI lint image uses Python 3.14; Windows CI Wine builder installs Python 3.11.9; Linux package image uses Debian Bookworm system Python).

## Repository Layout

```text
src/
  FFmpeg2Discord.py       # App entry point, UI controller, settings, tool discovery
  FFmpeg2DiscordUI.ui     # Qt Designer XML UI loaded dynamically at runtime
  encoder.py              # QThread worker for video, audio, and image compression
  utils.py                # ffprobe metadata inspection, size/time helpers, cleanup
scripts/
  deps-common.sh          # Single source of truth for required FFmpeg encoders/muxers
  build-deps.sh           # Native Linux build of SVT-AV1 + slim shared FFmpeg
  build-appimage.sh       # PyInstaller (--onefile) + appimagetool packaging
  build-deps-windows.sh   # mingw-w64 cross-build of Windows tools + jpegoptim.exe
  build-windows.ps1       # PyInstaller (--onedir) build (native Windows or Wine)
  release.py              # Tag-only GitLab & GitHub release publisher
appimage/
  AppRun                  # AppImage entrypoint (sets PATH, LD_LIBRARY_PATH, GSETTINGS_BACKEND)
  ffmpeg2discord.desktop  # Desktop entry for AppImage
.devops/
  Dockerfile.lint         # Pre-commit CI image (python:3.14-slim)
  Dockerfile.package      # Linux AppImage build & release image (debian:bookworm-slim)
  Dockerfile.wine         # Multi-stage Wine + mingw-w64 + pwsh Windows build image
.gitlab-ci.yml            # GitLab CI pipeline (build_image, lint, package, release)
.pre-commit-config.yaml   # gitleaks, ruff, bandit, shellcheck, prettier, standard hooks
pyproject.toml            # Ruff configuration
requirements.txt          # Pinned Python dependencies
```

Gitignored local/build artifacts include `venv/`, `tools/`, `AppDir/`, `build/`, `dist/`, `*.spec`, `*.AppImage`, `FFmpeg2Discord-x86_64-*/`, `*.exe`, `*.dll`, and `*.log`.

## Architecture & Key Modules

### `src/FFmpeg2Discord.py` & `src/FFmpeg2DiscordUI.ui`

- Loads `FFmpeg2DiscordUI.ui` via `uic.loadUiType` (checks `sys._MEIPASS` first for PyInstaller bundles, then the directory of `FFmpeg2Discord.py`).
- `ffmpeg2discord` inherits from `(Ui_MainWindow, QObject)` and delegates encoding to a `src/encoder.py` `encode(QThread)` instance via Qt signals/slots.
- Persists UI state via `QSettings("ffmpeg2discord", "settings")`.
- Audio checkboxes are mutually exclusive where conflicting: checking **Remove Audio** (`checkBox_2`) unchecks **Mix Audio** (`checkBox`) and **Normalize Audio** (`checkBox_3`), and vice versa.
- **Tool discovery (`checkForTools`):** Appends `.exe` on Windows (`os.name == "nt"`), then checks in order:
  1. `sys._MEIPASS/tools/<tool>` (PyInstaller bundle)
  2. `<script_dir>/../tools/<tool>` (local/AppImage sibling `tools/` dir)
  3. `./tools/<tool>` (relative to CWD)
  4. System `PATH`
- UI widgets retain Qt Designer default names (`lineEdit`, `lineEdit_2`, `lineEdit_3`, `checkBox`..`checkBox_3`, `comboBox`..`comboBox_4`, `label`, `label_2`, `label_6`, `pushButton`, `progressBar`, `buttonBox`). Keep references in sync if modifying the `.ui` file.

### `src/encoder.py`

- Dispatches each selected file based on `utils.getFileInfo()` MIME/stream counts:
  - **Video** (`fileType == "video"` and `videoStreams != 0`): two-pass encode via `ffmpeg-progress-yield`, strips metadata/chapters, scales height from a fixed divisible-by-8 list (`2160` down to `72`), halves framerate when `currentPixelsPerSecond >= pixelsPerSecond * 4` (unless halved rate equals 24), and uses `yuv420p`.
    - `MP4 (H.264)`: `libx264` (`-preset veryslow -aq-mode 3`), `aac`, `-movflags +faststart`
    - `WEBM (VP9)`: `libvpx-vp9` (`-deadline good -cpu-used 1 -row-mt 1`), `libopus`
    - `WEBM (AV1)`: `libsvtav1` (`-preset 4 -svtav1-params tune=0:scd=1`), `libopus`
  - **Audio** (`fileType == "audio"` or video with 0 video streams): `libopus` in `WEBM (Video)` (160x120 black `libvpx-vp9` 1 fps stream), `WEBM`, or `OGG`. Supports `amerge` mixing, `loudnorm` normalization, stream copying when eligible, and mono downmix below 24 kbps.
  - **Image** (`fileType == "image"`): `WEBP` (`libwebp_anim`) or `JPG` (`mjpeg`). Tries lossless first (`jpegoptim --strip-all` for JPEG inputs; `libwebp_anim -lossless 1` for non-JPEG to WEBP), then binary-searches `-q:v` (`0..100` for WEBP, `1..31` for JPG where lower is higher quality/larger).
- Temporary files (intermediate audio, 2-pass log files, temp image) are written in `os.getcwd()` and removed by `utils.cleanUp()`.
- Final outputs are written alongside the input file with `_FFmpeg2Discord_` suffixes.

### `src/utils.py`

- `getFileInfo()` uses `mimetypes.guess_type()` and multiple `ffprobe` JSON calls (including `-count_packets` and summing packet sizes for audio bitrate).
- `calculateTargetFileSize()` returns target size in **bits** (`MiB = 8388608`, `MB = 8000000`), defaulting to `20` when input is blank.
- `createNoWindow()` returns `{"creationflags": subprocess.CREATE_NO_WINDOW}` on Windows to suppress console popups.

### Critical Cross-File Invariant

- **`scripts/deps-common.sh` must match `src/encoder.py`.** `REQUIRED_ENCODERS` (`libx264 libvpx-vp9 libsvtav1 libopus aac mjpeg libwebp libwebp_anim`) and `REQUIRED_MUXERS` (`mp4 matroska webm ogg webp image2 image2pipe`) control the slim FFmpeg builds and `verify_ffmpeg` checks for both Linux and Windows. If you add or change an encoder/muxer in `src/encoder.py`, update `scripts/deps-common.sh` accordingly (CI only rebuilds the package/wine Docker images when their watched files change).

## Local Development

```bash
# Install Python dependencies (PyQt6 is intentionally pinned to 6.9.1
# to avoid a problematic ICU runtime dependency)
pip install -r requirements.txt

# Ensure ffmpeg, ffprobe, and jpegoptim are on PATH or inside ./tools/
python src/FFmpeg2Discord.py
```

There is currently **no automated test suite** in this repository.

## Documentation

When an intentional code change makes `README.md` or `AGENTS.md` factually inaccurate, update the affected documentation in the same change. Do not make cosmetic or unrelated documentation edits. If it is unclear whether the code or documentation is wrong, ask rather than changing either.

## Code Style & Comments

- Keep code comments concise and not overly verbose; explain _why_ rather than restating obvious code.
- Do not use numbered comment lists (`1.`, `2.`, `3.`) or long divider banners (e.g. `--------------`).

## Linting & Formatting

Code quality checks are enforced via `.pre-commit-config.yaml` and run in CI (`lint` and `lint-secrets` jobs):

- **gitleaks** (secret scanning; `pre-commit` + CI `lint-secrets`)
- **ruff** (`ruff-check --fix` and `ruff-format`, `target-version = "py314"`)
- **bandit** (`-c pyproject.toml --severity-level medium`, `pre-push` + manual)
- **shellcheck** (`--severity=info --external-sources`)
- **prettier** (excludes `LICENSE.md`)
- **pre-commit-hooks** (merge/case conflicts, TOML/YAML/JSON/XML syntax, LF line endings, shebang/executable consistency, trailing whitespace, EOF newline)

Verify modified or newly created files with:

```bash
pre-commit run --files <file1> <file2> <file3>
```

## Build, Packaging & Releases

### Linux (AppImage)

- `scripts/build-deps.sh [tools-dir]` builds SVT-AV1 (LTO + PGO, shared) and a minimal shared FFmpeg into `tools/` and `tools/deps/lib/`. Use `--check <ffmpeg-binary> [library-dir]` to verify required encoders/muxers.
- `scripts/build-appimage.sh` reuses `tools/` or `$TOOLS_SEED` (`/opt/ffmpeg2discord/tools`), copies `/usr/bin/jpegoptim`, runs `pyinstaller --noconsole --onefile --optimize 2 --add-data "src/FFmpeg2DiscordUI.ui:." src/FFmpeg2Discord.py`, bundles shared libraries via `ldd`, fails if any non-excluded host library leaks (`verify_bundled_libs`), runs `build-deps.sh --check`, and packs `FFmpeg2Discord-x86_64-$APP_VERSION.AppImage` (zstd level 19). If `appimage/ffmpeg2discord.png` is missing, it generates a 1x1 dummy PNG.

### Windows (`--onedir` bundle)

- `scripts/build-deps-windows.sh [tools-dir]` cross-builds on Linux via mingw-w64: fetches prebuilt static `libx264`, `libvpx`, `opus`, `dav1d`, `libwebp` from MSYS2 (deletes `*.dll.a` so static `.a` archives are chosen), compiles static SVT-AV1 from source (LTO, no PGO), builds shared FFmpeg DLLs + `ffmpeg.exe`/`ffprobe.exe` + `libwinpthread-1.dll`, strips them, downloads `jpegoptim.exe` v1.5.6, and smoke-tests/verifies via Wine. Key configure flags: `--pkg-config=pkg-config`, `--pkg-config-flags=--static`, `--defsym,ftime64=_ftime64`.
- `scripts/build-windows.ps1` runs natively on Windows or on Linux via Wine (`pwsh -File scripts/build-windows.ps1`). Builds with PyInstaller `--onedir --noconsole --optimize 2`, bundles tools/DLLs from `$FFMPEG2DISCORD_TOOLS` or `tools/` (pass `-SkipTools` to rely on `PATH`), removes duplicate DLLs copied into `_internal/` (keeping `_internal/tools/`), and outputs `FFmpeg2Discord-x86_64-<ver>/`.

### CI/CD (`.gitlab-ci.yml`)

- Stages: `build_image` → `lint` → `package` → `release`.
- Base images in `.devops/` are rebuilt with `buildah` only when their respective Dockerfiles/deps change:
  - `lint`: `.devops/Dockerfile.lint`, `.pre-commit-config.yaml`
  - `package`: `.devops/Dockerfile.package`, `scripts/build-deps.sh`, `scripts/deps-common.sh`, `requirements.txt`
  - `wine`: `.devops/Dockerfile.wine`, `scripts/build-deps-windows.sh`, `scripts/deps-common.sh`
- `package-appimage` and `package-windows` run on tags, MRs, and branches. `package-windows` sets `DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1` for `pwsh` and executes under `xvfb-run -a`.
- `release` runs only on tags (`$CI_COMMIT_TAG`) via `python3 scripts/release.py`: zips the Windows bundle with `7zz`/`7z` (`-mx=9 -mm=Deflate`), uploads artifacts to the GitLab generic package registry, creates the GitLab Release from `CI_COMMIT_TAG_MESSAGE`, and mirrors to GitHub Releases when `GH_TOKEN` is set (target repo from `GH_REPO` or `CI_PROJECT_PATH`). Annotated tags should carry the release notes (`git tag -a vX.Y.Z -F release-notes.md`).
