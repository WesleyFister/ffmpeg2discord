### FFmpeg2Discord

Frustrated by manually using ffmpeg to compress videos to get around Discord's 10 MiB file size limit, I wrote a simple graphical Python program to automate the process. This program works for both Windows and Linux systems.
<p align="center">
    <img src="assets/screenshot.png" width="50%" height="50%">
</p>

### Warning

This program is very CPU intensive and on my i7 8086k it took about 3 minutes to compress a 1 minute 1080p 60 FPS video.

### Features

- 100% offline, opensource and private
- Ability to compress videos, images and audio
- Set desired file size in MiB or MB (Default 10 MiB)
- Pick your output format: MP4 (H.264), WEBM (VP9) or WEBM (AV1) for video, WEBM or OGG for audio, WEBP or JPG for images
- Trim videos and audio
- Remove audio
- Mix audio tracks (useful if you record your gameplay and mic audio separately)
- Normalize audio to a consistent level of volume
- Two-pass encoding that automatically scales down resolution and framerate to hit the target file size while mantaining optimal quality
- Tries lossless compression first (jpegoptim for JPGs, lossless WebP) before falling back to re-encoding
- Removes metadata
- Batch processing

### Install

The easiest way to get up and running on Linux is to head over to the releases section and download the AppImage. After that all you need to do is double click it.

Alternatively you can install the dependencies and run the Python script.

To do so, install FFmpeg (with ffprobe) and jpegoptim to your system's path.

Then:
`pip install -r requirements.txt`

And run:
`python src/FFmpeg2Discord.py`

### Build binaries

You can build a Windows binary with `scripts/build-windows.ps1` (PowerShell). It creates a virtualenv, installs `requirements.txt` and runs PyInstaller (in `--onedir` mode) to produce a `FFmpeg2Discord-x86_64-<short-sha>/` folder containing `FFmpeg2Discord.exe` plus the Qt `.ui` file, `ffmpeg.exe`, `ffprobe.exe`, `jpegoptim.exe` and the FFmpeg DLLs (so it is self contained — no PATH setup needed). `--onedir` ships the runtime as loose files rather than one compressed archive, so there is no per-launch extraction to a temp dir and startup is faster; `--optimize 2` trims the bundled bytecode. The `<short-sha>` comes from `$CI_COMMIT_SHORT_SHA`, falling back to `git rev-parse --short HEAD` and then `local`; pass `-OutputName` to override it.

The bundled tools are cross-built for Windows by `scripts/build-deps-windows.sh`: like the Linux `build-deps.sh` it compiles only SVT-AV1 from source (LTO-optimized) and pulls the other codecs (x264, libvpx, opus, dav1d, libwebp) as prebuilt static mingw-w64 libraries from MSYS2, then links a slim FFmpeg with shared libraries (so ffmpeg.exe and ffprobe.exe load one copy of the FFmpeg libs instead of each embedding a duplicate) using just the encoders/muxers the app uses and downloads `jpegoptim.exe` from its official release. `build-windows.ps1` reads the tools from `$FFMPEG2DISCORD_TOOLS` (or a `tools/` folder) and embeds them; pass `-SkipTools` to build an exe that instead relies on the tools being on PATH.

Run it natively on Windows with `pwsh -File scripts/build-windows.ps1` (or `powershell -File ...`), or on Linux via Wine with `pwsh -File scripts/build-windows.ps1` — the script detects the host and routes the Windows Python/PyInstaller through Wine automatically. CI uses the latter: `.devops/Dockerfile.wine` builds an image with Wine + a Windows Python + PowerShell + the cross toolchain, cross-compiles the tools into the image, and the `package-windows` job bundles them into the app bundle and publishes it as an artifact.

On Linux, `scripts/build-appimage.sh` produces a self contained AppImage: it compiles FFmpeg, ffprobe and SVT-AV1 from source with `scripts/build-deps.sh` (or reuses a prebuilt `tools/` tree), copies jpegoptim from your PATH, bundles everything with the codec libraries it needs and packs it with `appimagetool`. This is also what CI uses to produce the release artifact.

`scripts/build-deps.sh` can also be run on its own to build just the command line tools into a `tools/` directory, which the program picks up before falling back to your system's PATH.

### Releases

This repository is developed on a private GitLab server so releases are built there and published automatically by its CI to GitHub. The pipeline builds the Linux AppImage and the Windows bundle, uploads both to the project's generic package registry, and creates a GitLab Release for the tag with the downloads attached. The tag's message becomes the release notes (so write them once with `git tag -a v1.2.3 -F release-notes.md`).

### License

Distributed under the GNU Affero General Public License v3.0. See [LICENSE.md](LICENSE.md) for details.
