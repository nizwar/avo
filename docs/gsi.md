# Generic System Images (GSI)

Avo starts Android from a Generic System Image that the user brings: AOSP's,
LineageOS, a TrebleDroid build. A GSI is only Android's system partition;
kernel, vendor and the rest come from the Cuttlefish image Avo already uses.
Avo ships and offers no GSI and no Google files.

Settings › Android › Change Android Version › **Use an Image on This Mac…**
(or the Setup Assistant) takes it. Code: `GenericSystem*.swift`,
`AndroidImageSwitch.swift`, `SuperImage.swift`, `EROFS*.swift` in AvoPackages.

## Adding one

- **Files.** `.img` (raw or sparse), and `.zip`, `.gz` or `.xz` with one in it.
  A quick look at the chosen file comes first (`AndroidImageInstaller.choice`);
  an archive that does not say its version is unpacked and checked again.
- **Checks** (`GenericSystemIdentity`), each with its own sentence: arm64 (not
  x86, not 32-bit ARM), Android 17 or newer, really a system image, not
  damaged (CRC of gz and zip, xz's own check, the ext4 and EROFS structures),
  the disk space. `user` and `userdebug` builds are both taken.
- **Its Cuttlefish image.** One of the same API level: the tested build first,
  then the one in use, then the newest. When there is none, the app says that
  a GSI is only a part of Android, offers that download, and adds the GSI
  after it (`AfterInstall.addSystem`).
- **The image folder** `images/gsi-<version>-<build>-<hash of the system>`:
  - every file of the Cuttlefish image as an APFS clone. The copy is complete:
    the Cuttlefish image can be removed;
  - a new `super.img` with the GSI in `system_a` (`SuperImage`, liblp's table
    for every slot and backup). vendor, vendor_dlkm, odm_dlkm and system_dlkm
    stay Cuttlefish's, because the kernel modules have to match the kernel;
  - Avo's additions in odm (below);
  - `vbmeta.img` with flag 1 (`HASHTREE_DISABLED`), in this folder only. Avo's
    own images keep verified boot;
  - a manifest with `"format": "gsi"` and `system`: name, variant, the build it
    is based on and the number of Avo's additions. An older Avo does not list it.

A GSI brings its own product and system_ext and names Cuttlefish's in its
`skip_mount.cfg`. Those it names are left empty, which saves 490 MB; those it
does not name stay (`GenericSystemImage.skippedPartitions`).

### Avo's additions (odm)

On its own images Avo changes a few files in the running Android, as root. A
GSI often has no root, and its SELinux policy keeps the audio HAL from files in
/data. The odm partition is where a device puts its own additions, so Avo puts
two there (`GenericSystemParts`, written by `EROFSAdditions`):

- `/odm/overlay/AvoDisplays.apk`: `config_localDisplaysMirrorContent=false`, so
  that every window shows its own app instead of a copy of the main screen.
  (Desktop mode does that too, but adds a taskbar and freeform windows.)
- `/odm/etc/*audio_policy_configuration.xml`: the vendor's, without the ports
  that skip the mixer (`GuestAudioPolicy`), whose sound never arrived.

`GenericSystemParts.version` goes up with every change of these. Adding the
same file again renews an image made before, and the next start renews the
copies in its data folder.

## Data

A GSI always has apps and data of its own; there is no choice to use the old
ones. `system` in the image's manifest, in `data-location.json` and in the data
folder's manifest says whose they are.

- **Places.** `systems/<image>/Avo Android Data` in Avo's own storage, or a
  folder the user chose for that image. Where the data of the others waits is
  in `systems/places.json` (`AndroidDataPlaces`, the daemon's).
- **Changing.** `AndroidImageStore.use` selects the image, then the daemon
  moves Android to its data (`StorageChangeAction.followImage`): new the first
  time, as it was left later. Nothing is copied or erased. When it fails, the
  image before comes back with its own data. When the daemon does not answer,
  the image stays chosen and the next start brings its data
  (`DaemonCore.bringImagesData`).
- **A wrong pair never starts**: the daemon refuses it at the start, and also a
  folder of another system in Settings › Storage.
- **Checkpoints and Reset Android** belong to the data in use: a reset of the
  GSI leaves the other Android alone.
- **Removing** a GSI asks whether its apps and data go too. Kept, they are used
  again when the same file is added again.

Why (tried twice with a throwaway disk that Cuttlefish had made, then one
start of the GSI):

- the GSI does not start on it (`netbpfload-missing`);
- Cuttlefish does not start on it any more either: vold cannot read the key of
  /data (KeyMint -33, invalid key blob). The likely reason is that the GSI's
  newer security patch upgraded the key, which an older one may not use;
- putting back the old metadata.img alone does not help. userdata, metadata,
  misc and frp together, saved before, bring everything back.

## How it starts

- `--selinux-enforcing`: a GSI has no rules for a permissive Avo, and an image
  that enforces is what its apps expect.
- `ro.debuggable=1` and `ro.adb.secure=0`, for this image only: without them a
  `user` build has no ADB, which Avo's daemon works through.
- `AVO_GFXSTREAM_SEQNO_SKIP_MS=150`: the layer that keeps the guest's Vulkan
  driver from stopping an app needs root, so the renderer lets go of a command
  that never came (docs/engine.md, "sequence gate").
- The image's setup wizard is turned off: Avo sets Android up as always.
- HostAgent asks once for `su`. Without it, steps that change files in Android
  stay out, and the rest runs as the shell user, with another command where
  Android refuses the usual one (`MacState.timeZoneCommand`). Neither GSI below
  has `su`, the `userdebug` LineageOS included.

## What works

Measured on 2026-12-30 on an M4 Pro with 24 GB, through Avo's daemon, on
Cuttlefish 16644040 (Android 17, patch 2026-06-05).

| | AOSP GSI | LineageOS 24.0 |
|---|---|---|
| File | `aosp_arm64-exp-CP3A.260905.010-16176746` (.zip) | `lineage-24.0-20261107-UNOFFICIAL-gsi_arm64` (.img.gz) |
| Build | `user`, patch 2026-09-05 | `userdebug`, patch 2026-11 |
| First start, on new data | 75 s | 84 to 97 s |
| Later starts | 6.5 to 8.5 s | 10.5 to 18.6 s |
| Home, and each app in a window of its own | works | works |
| Graphics on the GPU | OpenGL ES 3.1 (ANGLE) | the same |
| SuperTuxKart, 1.5, about 12 s of play | 62.1 fps, 0 frames dropped | 61.9 fps, 0 dropped |
| Touch through Avo's windows | works, played the game | works |
| Time zone, clock, dark mode like the Mac, the time after a pause | works | works |
| Sound | AAudio goes through the mixer in all modes; muted, nobody listened | the same |
| Internet, DNS | works | works |
| Installing an APK | 1.9 s | 5 s |
| Changing to Cuttlefish and back, checkpoint, Reset Android | not run | works, all data as left |
| Eight starts in a row, 56 app starts | not run | all fine, 0 "not responding" |

Off on a GSI:

| Part | Why |
|---|---|
| Root (Magisk) | the patched init_boot is Cuttlefish's; the setting stays for Avo's own images |
| Google apps through Avo | no `su`, `remount` or overlays. A GSI that comes with them is the way |
| Fingerprints | Android lets only root manage them from its shell |
| The graphics and OpenGL ES 3.2 of another phone, Avo's Vulkan layer | need root |
| Setting the volume exactly | needs root; Avo presses the volume keys instead |
| Avo's camera directions | need root; Android listed three cameras, front and back |
| Avo's faster window resizing and shorter sound delay (GuestComposer, GuestAudioHal) | they change vendor files, which needs root and overlays |

The parts that change vendor files know them by the files' own hashes, and
those are the same here. That is not enough: they also need root, overlays or a
permissive Android, and check for them. GuestAudioHal never runs where SELinux
enforces: it left the audio HAL restarting for good.

## The first trial

Before the app could do any of this: `avo-vmm` of Avo 1.2.0 by hand, with the
AOSP GSI, `--mem 4096 --cpus 4`.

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

### Root for the trial on a `user` GSI

Android's own way for tests is a debug ramdisk: `/force_debuggable`,
`/adb_debug.prop` (both already used for Avo's properties) and
`/userdebug_plat_sepolicy.cil`. The last is missing from this GSI. The trial
made one from the GSI's `plat_sepolicy.cil`, `(typepermissive su)` and the `su`
rules of the Cuttlefish build's policy, and added it to a copy of init_boot.img
(`--init-boot`). `adb root` then gives uid 0 while everything else stays
Enforcing. The app does none of this.

## Not tested

- GSIs without a `skip_mount.cfg`, TrebleDroid's, one with Google apps, and one
  with `su`. A compressed EROFS image is read, but none was started.
- Sound by ear, the microphone, camera pictures, Bluetooth devices, video
  playback, Vulkan games, and runs of hours.
- Google sign-in on a GSI with Google apps.
- The file dialog and the confirmations by hand: the same code ran without
  windows, and the pages were rendered to pictures.
