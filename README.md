# Emby HEVC QSV Bitrate Cap Fix

Fixes Emby's incorrect 39 Mbps cap on Intel QSV HEVC hardware encoding.

## The Problem

Emby misreads the Intel QSV runtime's HEVC encoder capability. It interprets HEVC Level 5.1 as a hard **40,000 kbps (39 Mbps)** bitrate cap. When content exceeds this threshold, Emby falls back to **software `libx265` encoding**, which pins all CPU cores — even though the Intel GPU handles 100+ Mbps just fine.

This affects **all Intel QSV devices**: iGPUs (UHD 630/730/770, Iris Xe, etc.) and discrete Arc GPUs (A380, A750, A770, etc.).

### Before the fix

```
HEVC QSV Encoder: MaxBitRate = 39 Mbit/s   ← Emby's incorrect cap
4K HEVC content at 51 Mbps → exceeds cap → falls back to libx265 (SOFTWARE)
CPU usage: 100% across all cores
```

### After the fix

```
HEVC QSV Encoder: MaxBitRate = 156 Mbit/s  ← Corrected cap
4K HEVC content at 51 Mbps → under cap → uses hevc_qsv (HARDWARE)
CPU usage: 3%
```

## Root Cause Analysis

The chain of events:

1. **Intel's QSV runtime** (`libmfx-gen` / `vpl-gpu-rt`) reports `MaxLevel = 153` for HEVC encoding when queried at runtime
2. **Emby's `ffdetect`** reads this value and passes it to the server
3. **`Emby.Media.Model.dll`** maps value `153` to the enum `HevcLevel51`
4. **`HevcLevel51`** has a .NET attribute `[MaxBitRateK(40000.0)]`
5. Emby converts this using a factor of 1024 (not 1000): `40000 × 1024 = 40,960,000 bps`
6. Displayed as `40960000 / 1024 / 1024 = 39 Mbit/s`

**The irony**: Intel's driver source code ([`vpl-gpu-rt`](https://github.com/intel/vpl-gpu-rt)) actually reports `MaxcodecLevel = MFX_TIER_HEVC_HIGH | MFX_LEVEL_HEVC_62` (Level 6.2 High Tier) in `hevcehw_base_query_impl_desc.cpp`. The Level 5.1 comes from a runtime query that returns the *minimum* level for the current encoding parameters, not the hardware's maximum capability.

Direct `ffmpeg` testing confirms the hardware encodes at 100+ Mbps without issues:

```bash
# This works perfectly — proves the GPU can do it
ffmpeg -hwaccel qsv -i input_4k_hdr.mkv -c:v hevc_qsv -b:v 80M -y output.mkv
```

## The Fix

A **2-byte hex patch** to `Emby.Media.Model.dll` that changes the `MaxBitRateK` attribute on `HevcLevel51` from `40000.0` to `160000.0` (IEEE 754 double precision).

| Offset | Before | After | Meaning |
|--------|--------|-------|----------|
| Varies by version | `E3 40` | `03 41` | 40000.0 → 160000.0 (kbps) |

The script finds the correct offset automatically by searching for the byte pattern and verifying it's surrounded by other HEVC level values (Level 4.0, 5.0, 5.2) as a safety check.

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
- **Intel QSV hardware** (any Intel GPU with QuickSync — iGPU or Arc)
- **Perl 5.10+** on the Docker host (pre-installed on most Linux distros)
- **Docker CLI** access on the host

## Tested On

| Component | Version |
|-----------|----------|
| Emby Server | 4.9.x |
| Container | `emby/embyserver:latest` |
| GPU | Intel Arc A380 (DG2), Intel UHD 770 (i5-13600K) |
| Host OS | Unraid 7.x |
| Intel Driver | `libmfx-gen` 1.2.15, `iHD_drv_video` 25.2.4 |

Should work on any Docker host (Ubuntu, Debian, Fedora, etc.) with Intel QSV hardware.

## Related

- [Emby Community Thread: Intel QuickSync H.265 max bitrate 39 Mbit/s](https://emby.media/community/index.php?/topic/146117-intel-quicksync-h265-max-bitrate-39mbits-falls-back-to-software-encoding-above-this-threshold/)
- [Intel vpl-gpu-rt source code](https://github.com/intel/vpl-gpu-rt) — shows the driver reports Level 6.2, not 5.1
- [HEVC Level/Tier bitrate tables](https://en.wikipedia.org/wiki/High_Efficiency_Video_Coding_tiers_and_levels)

## License

MIT — do whatever you want with it.
