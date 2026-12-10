# GPU acceleration audit (2026-12-10)

Hardware: AMD RX 5500 XT (Navi 14, gfx1012, 4 GB), kernel amdgpu, Mesa radeonsi/RADV 26.x. VA-API (`/dev/dri/renderD128`):
H.264 and HEVC (8/10 bit) decode and encode, VP9 decode, MPEG-2/VC-1 decode, JPEG decode. No AV1 at all (Navi 14 has
no AV1 block), no OpenCL runtime installed (ROCm does not officially support gfx1012).
`hardware.graphics.enable = true` in `hosts/awesomemediaserver/hardware.nix`; no amdvlk, no 32-bit stack on the host
(the Steam container brings its own Mesa), `LIBVA_DRIVER_NAME` is not needed (libva finds radeonsi by itself;
jellyfin-ffmpeg in Immich opens the device without the variable). Power: `power_dpm_force_performance_level=auto`, the
GPU idles at 200 MHz and clocks up on load (seen 16 % busy during a live stream); nothing to change.

| Workload | GPU possible? | State | Evidence |
|---|---|---|---|
| Immich video encode (h264) | yes, VA-API | already on (`accel = "vaapi"`) | transcode job runs `h264_vaapi` |
| Immich video decode | works, but wrong output | **left off** (`accelDecode = false`) | see below |
| Immich machine learning (CLIP, faces, OCR) | see the ML section | see below | |
| Immich thumbnails, image resize | no (libvips/sharp are CPU only) | CPU | |
| Music: Opus/AAC/MP3 encode | **no**: no GPU audio encoder exists (VA-API, AMF, NVENC have none; audio codecs are not GPU friendly) | CPU, already tuned | below |
| Navidrome transcoding | no (audio, same reason); the library is Opus so clients mostly get the file as it is | CPU | |
| Octo / yt-dlp (ffmpeg remux) | no (stream copy, no re-encode) | CPU | |
| Wolf stream encode (Steam) | yes | already on: `vah264enc`/`vah265enc` in `modules/apps/gaming/wolf-gstreamer.toml` (zero copy via `vapostproc`); no software encoder is configured, so a GPU failure fails loudly | Wolf logs show `gstvaencoder` |
| Steam client UI (steamwebhelper) | yes | on: `webhelper_gpu.txt` reports ANGLE on `radeonsi navi14`, `gpu_compositing`, `rasterization`, `2d_canvas`, `webgl` enabled | read from the live session |
| Games (Vulkan) | yes | RADV Navi14 is the default device (`steamsysinfo`: `default_gpu_id` = RADV); llvmpipe is listed second and is never chosen | read from the live session |
| Neural image compression (CompressAI) | not realistically | not installed (trial was rejected) | below |

## Immich video decode: tested, rejected

Method: 24 random library videos (and 100 for the statistics), Immich's own command generator
(`dist/utils/media.js` of the running 3.4.2) fed with `ffprobe` data, run with `accelDecode` false and true through
the same `jellyfin-ffmpeg`, `nice 19`, first 60 s of each file, CPU time = user + sys.

- CPU time drops 10-30x with hardware decode (examples: 1080p HEVC 19 s clip 17.5 s -> 1.0 s; 4K HLG HEVC 9 s clip
  114 s -> 1.2 s; 886x1920 H.264 97 s clip 21.5 s -> 2.8 s). Wall time is about the same (the GPU encode is the limit).
- When the unrotated H.264 case is compared frame for frame the two outputs match (SSIM 1.0).
- **Rotated phone videos come out sideways**: Immich's hardware-decode command uses `-noautorotate` and scales the coded
  frame; with this ffmpeg the output file has no display matrix (software decode rotates the pixels, so it is right).
  58 of 100 sampled videos carry a 90 degree rotation, 22 are HDR (HLG) and 49 are HEVC. Immich only falls back to software
  decode when ffmpeg exits with an error, and here it does not, so the fallback cannot save it.
- 2 of 100 sampled files are damaged (`moov atom not found`); they fail the same way with either setting (Immich
  marks the job failed).

So `accelDecode` stays `false`; encode is on the GPU already. Re-test after an Immich or jellyfin-ffmpeg bump
(a rotated sample must come out with the same displayed size and orientation as the software-decode result).

## Music encoding (CPU)

No GPU Opus/AAC/MP3 encoder exists in VA-API, VCN, AMF or ffmpeg. The CPU path is already efficient: libopus 1.6.1
(SIMD enabled), `opusenc --vbr --bitrate 192`, a 157 s lossless track encodes in 2.0 s CPU (about 80x real time per
core), 6 parallel workers for the migration and 3 for the timer, `Nice=19`, `CPUSchedulingPolicy=batch`, idle I/O class.
The migration is limited by reading the old HDD pool, not by the CPU.

## Immich machine learning (CLIP, faces, OCR): not enabled

- nixpkgs 26.11 can build ONNX Runtime with the MIGraphX execution provider (`onnxruntime.override { rocmSupport = true; }`;
  the ROCm libraries come from the binary cache, onnxruntime itself builds in about 2.5 h on 4 cores). Immich 3.4.2
  (`immich_ml/sessions/ort.py`) supports `MIGraphXExecutionProvider`. Built and loaded fine on this box (provider list
  `MIGraphX, OpenVINO, CPU`); OpenVINO is Intel-only, DirectML is Windows-only, the ROCm EP no longer exists in ORT 1.27.
- Not enabled, because it could not be verified here: gfx1012 is not an officially supported ROCm target (nixpkgs builds the
  libraries for gfx1010/1030 and newer; running RDNA1 needs the `HSA_OVERRIDE_GFX_VERSION` hack, which is known to give wrong
  results or GPU hangs on some kernels), and the check against CPU embeddings was NOT run: two Steam sessions were live and a
  GPU fault would reset the card under the stream. The 4 GB of VRAM is also shared with games (Immich ML is frozen during
  streams anyway).
- The CPU is not the problem: on the busy server a CLIP image embedding takes about 40 ms, face detection 60 ms and face
  embedding 50 ms per image (ONNX Runtime CPU, nice 19). A GPU would save minutes per thousand photos, once.
- To retry when nobody is streaming (`homelab-gaming-mode status` shows `"active": false`): the scratch dir
  `/srv/scratch/mltest` on the server holds `ml_test.py` (runs the three cached models on 8 previews, `cpu` or `gpu`) and
  `ml_cmp.py` (min cosine and max abs difference), with the ROCm-enabled python at `./pyenv/bin/python`. Accept only if the cosine
  is above 0.999 for every output and there is no hang or reset in `dmesg`; then override `onnxruntime` for the Immich ML package.

## Neural image compression (CompressAI): report only

CompressAI is PyTorch. nixpkgs' ROCm PyTorch targets gfx1010/1030 and newer, not gfx1012, so it would need the same override hack
as above plus a multi-hour local PyTorch-ROCm build; nothing was installed. On the CPU a trial is simply slow, which is acceptable
for the evidence-only trial.
