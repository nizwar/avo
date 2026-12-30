# Generic System Images: can Avo start one?

Yes. This is the bring-up record of 2026-12-30: an AOSP GSI of Android 17 on
the vendor, kernel and everything else of the Cuttlefish image Avo already
uses. It is a trial, not a feature: nothing in the app offers a GSI yet.

| | |
|---|---|
| Base | Cuttlefish `aosp_cf_arm64_only_phone` 16644040, CP2A.260605.016, `userdebug`, patch 2026-06-05 |
| GSI | `aosp_arm64-exp-CP3A.260905.010-16176746`, `user`/release-keys, patch 2026-09-05, raw ext4, 2.07 GB |
| Engine | the avo-vmm of Avo 1.2.0, unchanged, `--mem 4096 --cpus 4`, gfxstream |

Avo ships no GSI and no Google files: the user brings the file.

## How it is built

`GenericSystemImage.makeImage` (AvoPackages) makes an image folder of its own:

- every file of the Cuttlefish image as an APFS clone;
- a new `super.img` with the GSI in `system_a` (`SuperImage`, liblp's table for
  every slot and backup). vendor, odm, vendor_dlkm, odm_dlkm and system_dlkm
  stay Cuttlefish's: the kernel modules have to match the kernel;
- `vbmeta.img` with flag 1 (`HASHTREE_DISABLED`), for this folder only.

avo-vmm starts it like any image, and a Cuttlefish image keeps its disks and
bootconfig. Building took 5 s and 2.8 GB of disk.

```swift
try GenericSystemImage.makeImage(in: folder, base: cuttlefish, system: systemImg, emptied: ["product", "system_ext"])
```

```sh
AVO_VMM_MUTE=1 avo-vmm cuttlefish <folder> --instance <i> --runtime <r> --disks <d> --userdata <new sparse file> \
  --cpus 4 --mem 4096 --display 1080x1920 --density 320 --properties <props> --exit-on-reboot \
  --gpu gfxstream --gfxstream-dir <…>/Resources/gfxstream --no-microphone --cameras back,front --bluetooth <rootcanal>
```

## What starts

`sys.boot_completed`, from the start of avo-vmm, on new data (one run each;
load average 3 to 8, other work on the Mac):

| Variant | Home | Notes |
|---|---|---|
| Cuttlefish 16644040, unchanged (control) | 13 s | again: 4 to 6 s |
| GSI, flag 1, Avo's properties of today | 79 s | no ADB: a `user` build does not start adbd |
| GSI, flag 1, debug properties | 73 s | ADB works, no root. Again: 4 s |
| GSI, vbmeta.img unchanged | 67 s | dm-verity on, with the GSI's own footer |
| GSI, flag 1, product and system_ext emptied | 69 s | |
| GSI without its footer, vbmeta.img unchanged | no | "dm-verity device corrupted", restarts after 0.3 s |
| GSI without its footer, flag 1 | 70 s | |

**Flag 1 is the variant to use**: it takes a system partition with and without
a footer. product and system_ext can stay or go, because the GSI has its own
and skips Cuttlefish's (`skip_mount.cfg`); emptying them saves 490 MB. A GSI
without that list was not tried.

The first start is slow because this GSI has 28 compressed APEXes, which
Android unpacks onto new data once.

## What works

"root" is the GSI with a debug policy, see below.

| Part | GSI | Evidence |
|---|---|---|
| Home, launcher, Settings | works | screenshots |
| GPU (SurfaceFlinger, GLES app) | works | ANGLE on gfxstream; the test app at 60 fps, as on the control |
| OpenGL ES 3.2 | normal apps get 3.1 | Avo still promises 3.2 (`exposesES32`); a debuggable app gets 3.2 through the sync layer |
| Touch, two fingers | works | the test app's events |
| Sound | works | the 440 Hz tone in the recording ring, 96,000 of 96,000 frames; muted, nobody listened |
| Internet | works once Wi-Fi is on | HTTPS 204. This GSI starts with Wi-Fi off; the daemon's `cmd wifi` commands work without root |
| Installing an APK, restart, data kept | works | |
| VINTF | all GOOD | `vintf` |
| ADB | fails without the debug properties | adbd stopped; with `ro.debuggable=1`, `ro.adb.secure=0` it connects |
| `su 0`, so every root step of the daemon | fails | the GSI has no `su` |
| `adb root` | fails; works with a debug policy | "Could not set SELinux context" |
| `remount`, `avbctl`, so Google apps through Avo | fails | not in this GSI |
| SELinux | Enforcing | a `user` init ignores `androidboot.selinux=permissive` |
| Thread radio restarts | same as the control | |

Avo's parts inside Android. They match the vendor fingerprint or a hash of the
vendor file they change, not the system's fingerprint, and all four vendor
files have the hashes Avo knows. "Ran" means Avo's own script ran as root in
the GSI:

| Part | GSI | Evidence |
|---|---|---|
| GuestCamera | works with root | ran: cameras "front, front" became "back, front" (no picture tried) |
| GuestAudioHal | **breaks sound with root** | ran, then the HAL stays `restarting`: SELinux denies `nosuid_transition` for a program bound from /data |
| GuestGfxstreamSync | installs with root, but only debuggable apps load it | ran; a `user` build loads layers for no other app |
| GuestComposer | stands aside | ran, exit 1: no overlay on /vendor and /system |
| GuestVulkanWrapper | stands aside | the same; the driver's hash matches |
| GuestCamera's features file | stands aside | the same |
| GuestGLESWrapper | stands aside | ANGLE is in the system partition: another hash |

The hash of the vendor file is the right key, but not enough: a part also needs
root, overlays or a permissive Android, and has to check for them. GuestAudioHal
does not, and must not run where SELinux enforces.

### Root on a `user` GSI

Android's own way for tests is a debug ramdisk: `/force_debuggable`,
`/adb_debug.prop` (both already used for Avo's properties) and
`/userdebug_plat_sepolicy.cil`. The last is missing from this GSI. The trial
made one from the GSI's `plat_sepolicy.cil`, `(typepermissive su)` and the `su`
rules of the Cuttlefish build's policy, and added it to a copy of init_boot.img
(`--init-boot`). `adb root` then gives uid 0 while everything else stays
Enforcing. A `userdebug` GSI has `su` and should need none of this (not tried).

## Data

**A GSI must have data of its own.** Tried twice with a throwaway disk: made by
Cuttlefish (and started again by it), then one start of the GSI.

- The GSI does not start on it (`netbpfload-missing`).
- Cuttlefish does not start on it any more either: vold cannot read the key of
  /data (KeyMint -33, invalid key blob). The likely reason is that the GSI's
  newer security patch upgraded the key, which an older one may not use.
- Putting back the old metadata.img alone does not help. userdata, metadata,
  misc and frp together, saved before, bring everything back.

`AndroidImageStore` reads an image's build from vbmeta.img, which is
Cuttlefish's in a GSI folder: to the store the two are the same build, and it
would use the data silently and keep the old super copy. The manifest needs to
say that an image is a GSI before the app may select one. The verity flag is
also carried over between images of one Android version, which a way back to
Cuttlefish must not do.

## Not tested

- Any other GSI: LineageOS, TrebleDroid, `userdebug`, EROFS, without a
  `skip_mount.cfg`.
- The app itself: daemon, windows, display resizing, key mapping, clipboard,
  notifications, checkpoints, Reset Android, Magisk, Google apps.
- GuestAudioPolicy, which binds edited XML files from /data, and Avo's parts on the
  control in the same run: that they work there is known from the app, not from here.
- Camera pictures, microphone, Bluetooth devices, video playback, games,
  Vulkan apps, long runs, and sound by ear.
