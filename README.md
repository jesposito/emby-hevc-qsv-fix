# Emby HEVC QSV Bitrate Cap Workaround

A workaround for an issue where Emby's HEVC QSV encoder is capped at 39 Mbps due to HEVC Level 5.1 reporting from the Intel MFX runtime, causing a fallback to software encoding for high-bitrate content.

## The Problem

When HEVC encoding is enabled in Emby with Intel QSV hardware, the HEVC encoder's maximum bitrate is reported as **39 Mbit/s** (derived from HEVC Level 5.1, Main Tier). When content bitrate exceeds this threshold, Emby falls back to **software `libx265` encoding**, which is significantly more CPU-intensive.

In our testing, the Intel QSV hardware was able to encode HEVC at bitrates well above 39 Mbps when invoked directly via `ffmpeg`, suggesting the Level 5.1 reported by the MFX runtime may not reflect the hardware's actual encoding capability.

### Before

```
HEVC QSV Encoder: MaxBitRate = 39 Mbit/s
4K HEVC content at 51 Mbps → exceeds reported cap → falls back to libx265 (software)
Result: high CPU usage
```

### After

```
HEVC QSV Encoder: MaxBitRate = 156 Mbit/s
4K HEVC content at 51 Mbps → within cap → uses hevc_qsv (hardware)
Result: low CPU usage
```

## Background

The Intel MFX runtime (`libmfx-gen` / `vpl-gpu-rt`) returns `MaxLevel = 153` (HEVC Level 5.1) when Emby's `ffdetect` queries the HEVC encoder capabilities. `Emby.Media.Model.dll` maps this level to `[MaxBitRateK(40000.0)]`, which is displayed as "39 Mbit/s".

Interestingly, the Intel driver source code ([`vpl-gpu-rt`](https://github.com/intel/vpl-gpu-rt)) sets `MaxcodecLevel = MFX_TIER_HEVC_HIGH | MFX_LEVEL_HEVC_62` (Level 6.2 High Tier) in `hevcehw_base_query_impl_desc.cpp` — a higher level than what the runtime query returns. This suggests the Level 5.1 value may represent the minimum level for the default encoding parameters rather than the hardware's maximum capability.

In our testing, encoding at 50–80 Mbps via direct `ffmpeg` invocation with `hevc_qsv` worked without issue:

```bash
ffmpeg -hwaccel qsv -i input_4k.mkv -c:v hevc_qsv -b:v 80M -y output.mkv
```

**Note:** We have only tested this on an Intel Arc A380 (DG2). Behavior may differ on other Intel hardware generations. Please report your results if you try this on different hardware.

## What This Script Does

It applies a **2-byte hex patch** to `Emby.Media.Model.dll` that changes the `MaxBitRateK` attribute on the `HevcLevel51` enum from `40000.0` to `160000.0` (IEEE 754 double precision). This raises the reported cap from 39 Mbps to 156 Mbps.

| Offset | Before | After | Meaning |
|--------|--------|-------|----------|
| Varies by version | `E3 40` | `03 41` | 40000.0 → 160000.0 (kbps) |

The script finds the correct offset automatically by searching for the byte pattern and verifying it's surrounded by other HEVC level values (Level 4.0, 5.0, 5.2) as a safety check.

## Disclaimer

This script modifies a proprietary Emby Server binary. Use it at your own risk.

- This is an **unofficial community workaround**, not an endorsed solution
- It may not be appropriate for all hardware configurations
- Future Emby updates could change the DLL format, which would require script updates
- The script is designed to fail safely if it can't verify the patch target
- Always keep the backup and know how to revert

If Emby addresses this in a future release, this workaround will no longer be needed.

## Quick Start

```bash
# Download the script
curl -O https://raw.githubusercontent.com/jesposito/emby-hevc-qsv-fix/main/emby-hevc-qsv-patch.sh

# Apply the patch (replace 'embyserver' with your container name)
bash emby-hevc-qsv-patch.sh --container embyserver
```

Then enable HEVC encoding in Emby:
**Settings → Transcoding → Enable HEVC Encoding**

## Usage

```bash
# Apply the patch
bash emby-hevc-qsv-patch.sh --container <container_name>

# Check if the patch is active
bash emby-hevc-qsv-patch.sh --check --container <container_name>

# Revert to the original DLL
bash emby-hevc-qsv-patch.sh --revert --container <container_name>

# Set container name via environment variable
export EMBY_CONTAINER=embyserver
bash emby-hevc-qsv-patch.sh
```

## After Emby Updates

When Emby updates, the container image replaces the DLL with a fresh (unpatched) copy. Just re-run the script:

```bash
bash emby-hevc-qsv-patch.sh --container <container_name>
```

The script is idempotent — it detects if the patch is already applied and skips gracefully.

## Safety Features

- **Backup**: Original DLL is saved before every patch
- **Context verification**: Confirms the match is in the HEVC level enum by checking for neighboring level values (Level 4.0, 5.0, 5.2) within 512 bytes
- **Uniqueness check**: Aborts if multiple matches are found
- **Size verification**: Ensures file size is unchanged after patching
- **Post-patch verification**: Re-reads the patched file to confirm the new value is present
- **Idempotent**: Safe to re-run — detects if already patched
- **Revertible**: `--revert` restores the backed-up original DLL

## How to Verify It Worked

1. Open Emby dashboard
2. Go to **Logs** → find the latest `hardware_detection-*.txt` log
3. Search for the HEVC QSV encoder section
4. `MaxBitRate` should show **"156 Mbit/s"** instead of "39 Mbit/s"

## Requirements

- **Emby Server** running in Docker (`emby/embyserver`)
- **Intel QSV hardware** (Intel GPU with QuickSync)
- **Perl 5.10+** on the Docker host (pre-installed on most Linux distros)
- **Docker CLI** access on the host

## Tested On

| Component | Version |
|-----------|----------|
| Emby Server | 4.9.x |
| Container | `emby/embyserver:latest` |
| GPU | Intel Arc A380 (DG2) |
| Host OS | Unraid 7.x |
| Intel Driver | `libmfx-gen` 1.2.15, `iHD_drv_video` 25.2.4 |

If you test this on other hardware (older/newer iGPUs, other Arc cards, etc.), please open an issue with your results so we can track compatibility.

## Related

- [Emby Community Thread](https://emby.media/community/index.php?/topic/146117-intel-quicksync-h265-max-bitrate-39mbits-falls-back-to-software-encoding-above-this-threshold/) — other users observing the same 39 Mbps cap
- [Intel vpl-gpu-rt source code](https://github.com/intel/vpl-gpu-rt) — Intel's open-source QSV runtime
- [HEVC Level/Tier bitrate tables](https://en.wikipedia.org/wiki/High_Efficiency_Video_Coding_tiers_and_levels)
- [Emby Issue #3956](https://github.com/MediaBrowser/Emby/issues/3956) — bug report filed with Emby

## License

MIT
