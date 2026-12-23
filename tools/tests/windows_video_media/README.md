# WindowsVideoMedia integration checks

These checks use a six-second, 1920×1080, 60 FPS H.264 MP4 with 48 kHz stereo AAC. They need no game assets. Keep Madeira's `vendor/Madeira/tests/host/check-wg-parser.py` for synthetic MP4 demux, seek, orientation and sample-layout regressions.

## Source Reader probe

With FFmpeg (libx264 and AAC), Python 3, and LLVM-MinGW in PATH, generate the fixture and an x64 Windows test program.

```sh
tools/tests/windows_video_media/build-fixture.sh build/video-probe
```

Copy `reader.exe` and `sharedassets1.resource` together to a folder in the guest, and run these commands from it with an ARM64EC session. Capture stdout and stderr in the Porthole game log. To reproduce the tested game configuration, set `env.MADEIRA_WG_VIDEO_FORMAT=i420` for this probe.

```text
reader.exe sharedassets1.resource
reader.exe sharedassets1.resource --basic
reader.exe sharedassets1.resource --dxgi
reader.exe sharedassets1.resource --get-transform
reader.exe sharedassets1.resource --unity
reader.exe sharedassets1.resource --unity-advanced
```

The test opens the bounded MP4 region through `IMFByteStream`, enumerates the source types and requests I420, NV12, YUY2, RGB32, ARGB32 and ABGR32 in separate readers. A pass requires `SetCurrentMediaType` to succeed, the negotiated subtype, frame size and rate to match, and the reader to deliver video and float PCM samples. `--basic` enables the Source Reader's basic video processing. `--dxgi` supplies a D3D11 device manager and requires a decoded sample even if a surface exposes no CPU byte count. A failure prints the actual HRESULT and the Video Processor and H.264 Decoder MFT activation results.

`--get-transform` follows the checked Unity 2019.3.15f1 player sequence after type selection. It requests `IMFTransform` with service `GUID_NULL` at the numeric video stream index, queries input and output types, and reads `MF_SA_MINIMUM_OUTPUT_SAMPLE_COUNT`. In addition to decoded video and AAC samples, it verifies that the MFT forwards the same `IMFSample` and that flush clears queued input. `--unity` repeats this sequence with a DXGI device manager and exercises Unity's optional stream attributes and separate ARGB32 video sample allocator. `--unity-advanced` also enables the advanced video processing flag used by Unity's format selection. The explicit I420/DXGI rejection remains visible in `--dxgi`.

The 986 reader logs the requested and selected video types, dimensions, frame rate and result during decoded native video setup and the transform service GUID, IID, index and result at lookup. For MFT candidates, class IDs, activation and input/output HRESULTs, use the per-game config `env.WINEDEBUG=err+all,trace+mfplat` during the test. The Source Reader and MFT enumeration both use the `mfplat` channel.

## Unity 2019.3.15f1 Windows player

Use an activated Unity 2019.3.15f1 Editor with Windows x86-64 player build support. Copy the `unity` directory to a writable project directory and place the generated `clip.mp4` at `Assets/Probe.mp4`. Then use the editor executable on that host.

```sh
Unity -projectPath /path/to/copied/project -batchmode -quit \
  -buildTarget Win64 -executeMethod BuildWindowsVideoMediaProbe.Build -logFile -
```

Keep the whole `Build` directory together. In Porthole, launch `WindowsVideoMediaProbe.exe` from it, with D3D11. The scene references an imported VideoClip so the player reads embedded video via Unity's Windows backend. The probe passes after two distinct decoded frames reach a 1920×1080 texture. It fails on a VideoPlayer error or after 25 seconds. The log marker is `[WindowsVideoMediaProbe]`.

## Rebuild the two ARM64EC modules

Use Wine commit `80c859a76e1073bd41095b1b0abc43135efdd475` and LLVM-MinGW `20260421` (UCRT). Apply `patches/0205-madeira-mf-native-rgb-wine.patch` and then `patches/0206-madeira-mf-native-transform-wine.patch`. Configure an out-of-tree build with `--enable-archs=arm64ec --without-x --disable-tests --without-freetype --without-gnutls --enable-winegstreamer`. As in Madeira's `build/wine-pe/build-modules.sh`, move `mfplat` and `mf` from `DELAYIMPORTS` to `IMPORTS` in the winegstreamer Makefile. Keep mfreadwrite's original `DELAYIMPORTS = mf` to match the pack. Build only `dlls/winegstreamer/arm64ec-windows/winegstreamer.dll` and `dlls/mfreadwrite/arm64ec-windows/mfreadwrite.dll`, and run `tools/package_pe.py` on each before staging. The replacements keep the stock import and export symbols, CHPE entry metadata and Wine resource registration. They use the base pack's existing Unix-call table and Apple decoder backends.
