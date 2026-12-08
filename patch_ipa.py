#!/usr/bin/env python3
"""
Pure-Python IPA patcher for "Мой МТС (Беларусь)" (v3.6.0+).
Works on Windows, macOS, and Linux with zero third-party dependencies.

What it does:
  1. Verifies the main Mach-O executable is decrypted (cryptid == 0).
  2. Copies MTSDarkMode.dylib into Payload/<App>.app/Frameworks/ (mode 0755).
  3. Injects LC_LOAD_DYLIB (@rpath/MTSDarkMode.dylib) into the arm64 Mach-O header.
  4. Sets FLTDisablePartialRepaint = true in Info.plist (prevents flashing on partial repaint).
  5. Optional: updates STORAGE_ACCESS_GROUP Team ID prefix (--team-id) for non-TrollStore sideloading.
  6. Optional: strips PlugIns/ extensions (--strip-plugins) for free 7-day Apple ID sideloading.
"""

import argparse
import os
import plistlib
import re
import struct
import sys
import zipfile
from pathlib import Path

MH_MAGIC_64 = 0xFEEDFACF
LC_SEGMENT_64 = 0x19
LC_LOAD_DYLIB = 0x0C
LC_LOAD_WEAK_DYLIB = 0x80000018
LC_REEXPORT_DYLIB = 0x8000001F
LC_ENCRYPTION_INFO = 0x21
LC_ENCRYPTION_INFO_64 = 0x2C
LC_RPATH = 0x8000001C

DYLIB_LOAD_PATH = "@rpath/MTSDarkMode.dylib"
ORIG_TEAM_ID = "N5NX4355DU"


def inject_load_dylib(macho: bytes, dylib_path: str) -> bytes:
    """Append an LC_LOAD_DYLIB command into a 64-bit little-endian Mach-O header."""
    if len(macho) < 32:
        raise ValueError("Mach-O binary is too small")

    magic, cputype, cpusubtype, filetype, ncmds, sizeofcmds, flags, reserved = struct.unpack_from(
        "<IIIIIIII", macho, 0
    )
    if magic != MH_MAGIC_64:
        raise ValueError(
            f"Expected 64-bit arm64 Mach-O (0x{MH_MAGIC_64:x}), got 0x{magic:x}. "
            "Universal/fat binaries are not handled by this script."
        )

    off = 32
    min_sect_off = len(macho)
    has_rpath_frameworks = False
    already_loaded = False

    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", macho, off)
        if cmd in (LC_ENCRYPTION_INFO, LC_ENCRYPTION_INFO_64):
            _coff, _csize, cryptid = struct.unpack_from("<III", macho, off + 8)
            if cryptid != 0:
                raise ValueError(
                    f"Binary is FairPlay-encrypted (cryptid={cryptid}). "
                    "Please provide a decrypted .ipa first."
                )
        elif cmd == LC_SEGMENT_64:
            nsects = struct.unpack_from("<I", macho, off + 64)[0]
            soff = off + 72
            for _ in range(nsects):
                _addr, _size, foff = struct.unpack_from("<QQI", macho, soff + 32)
                if 0 < foff < min_sect_off:
                    min_sect_off = foff
                soff += 80
        elif cmd in (LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB):
            name_off = struct.unpack_from("<I", macho, off + 8)[0]
            end = macho.index(b"\x00", off + name_off)
            existing = macho[off + name_off:end].decode("utf-8", "replace")
            if existing == dylib_path or existing.endswith("/MTSDarkMode.dylib"):
                already_loaded = True
        elif cmd == LC_RPATH:
            path_off = struct.unpack_from("<I", macho, off + 8)[0]
            end = macho.index(b"\x00", off + path_off)
            rp = macho[off + path_off:end].decode("utf-8", "replace")
            if rp == "@executable_path/Frameworks":
                has_rpath_frameworks = True
        off += cmdsize

    if already_loaded:
        print(f"  [=] {dylib_path} already present in Mach-O load commands")
        return macho

    if dylib_path.startswith("@rpath/") and not has_rpath_frameworks:
        dylib_path = "@executable_path/Frameworks/" + dylib_path.split("/", 1)[1]
        print(f"  [!] No @executable_path/Frameworks rpath found; switching to {dylib_path}")

    # struct dylib_command: cmd(4), cmdsize(4), name_offset(4), timestamp(4), current_ver(4), compat_ver(4), name\0...
    name_bytes = dylib_path.encode("utf-8") + b"\x00"
    raw_size = 24 + len(name_bytes)
    cmdsize = (raw_size + 7) & ~7  # 8-byte alignment required for 64-bit Mach-O
    padded_name = name_bytes + b"\x00" * (cmdsize - raw_size)

    header_end = 32 + sizeofcmds
    free_space = min_sect_off - header_end
    if cmdsize > free_space:
        raise ValueError(
            f"Not enough Mach-O header pad space: need {cmdsize} bytes, only {free_space} bytes free."
        )
    if any(b != 0 for b in macho[header_end:header_end + cmdsize]):
        raise ValueError("Mach-O header padding contains non-zero bytes; aborting to stay safe.")

    dylib_cmd = struct.pack(
        "<IIIIII",
        LC_LOAD_DYLIB,
        cmdsize,
        24,          # lc_str offset
        2,           # timestamp (standard value used by ld64 / insert_dylib)
        0x00010000,  # current_version 1.0.0
        0x00010000,  # compatibility_version 1.0.0
    ) + padded_name

    buf = bytearray(macho)
    buf[header_end:header_end + cmdsize] = dylib_cmd
    struct.pack_into("<II", buf, 16, ncmds + 1, sizeofcmds + cmdsize)
    print(f"  [+] Injected LC_LOAD_DYLIB '{dylib_path}' ({cmdsize} B; {free_space - cmdsize} B pad left)")
    return bytes(buf)


def patch_nib_white_bg(
    nib: bytes,
    rgb: tuple[float, float, float] = (0.0627451, 0.0627451, 0.0666667),
    require_launch_bg: bool = True,
) -> bytes:
    """In-place same-length NIBArchive patch turning white Flutter storyboard views dark (#101011)."""
    if len(nib) < 50 or nib[:10] != b"NIBArchive":
        raise ValueError("Storyboard nib is not a NIBArchive")

    def rv(b: bytes, p: int) -> tuple[int, int]:
        r = sh = 0
        while True:
            x = b[p]
            p += 1
            r |= (x & 0x7F) << sh
            if x & 0x80:
                return r, p
            sh += 7

    _u1, _u2, oc, oo, kc, ko, vc, vo, cc, co = struct.unpack_from("<10I", nib, 10)
    p = ko
    keys: list[str] = []
    for _ in range(kc):
        ln, p = rv(nib, p)
        keys.append(nib[p:p + ln].decode("utf-8", "replace"))
        p += ln

    p = vo
    vals: list[tuple[str, int, int, int, int, object]] = []
    for _ in range(vc):
        ki, p = rv(nib, p)
        vt_off = p
        vt = nib[p]
        p += 1
        vs = p
        if vt == 0:
            v, p = nib[p], p + 1
        elif vt == 1:
            v, p = struct.unpack_from("<H", nib, p)[0], p + 2
        elif vt == 2:
            v, p = struct.unpack_from("<I", nib, p)[0], p + 4
        elif vt == 3:
            v, p = struct.unpack_from("<Q", nib, p)[0], p + 8
        elif vt in (4, 5, 9):
            v = (vt == 5) if vt in (4, 5) else None
        elif vt == 6:
            v, p = struct.unpack_from("<f", nib, p)[0], p + 4
        elif vt == 7:
            v, p = struct.unpack_from("<d", nib, p)[0], p + 8
        elif vt == 8:
            ln, p = rv(nib, p)
            vs = p
            v = nib[p:p + ln]
            p += ln
        elif vt == 10:
            v, p = struct.unpack_from("<I", nib, p)[0], p + 4
        else:
            raise ValueError(f"Unsupported NIBArchive value type {vt}")
        vals.append((keys[ki], vt, vt_off, vs, p, v))

    p = co
    classes: list[str] = []
    for _ in range(cc):
        ln, p = rv(nib, p)
        n_ex, p = rv(nib, p)
        p += 4 * n_ex
        classes.append(nib[p:p + ln].rstrip(b"\x00").decode("utf-8", "replace"))
        p += ln
    if p != len(nib):
        raise ValueError("Unexpected trailing data in NIBArchive")

    buf = bytearray(nib)
    patched_bg_color = False
    patched_bg_img = False
    p = oo
    for _oi in range(oc):
        ci, p = rv(nib, p)
        vi0, p = rv(nib, p)
        vcnt, p = rv(nib, p)
        cname = classes[ci]
        ovals = vals[vi0:vi0 + vcnt]
        if cname == "UIImageView":
            for k, vt, vto, _vs, _ve, _v in ovals:
                if k == "UIOpaque" and vt == 5:
                    buf[vto] = 4  # UIOpaque = False (prevents opaque white/black box around PNGs)
        elif cname in ("NSString", "NSMutableString"):
            for k, vt, _vto, vs, ve, v in ovals:
                if k == "NS.bytes" and vt == 8 and v == b"LaunchBackground":
                    buf[vs:ve] = b"LaunchBgDisabled"  # exact 16 B -> transparent
                    patched_bg_img = True
        elif cname == "UIColor":
            fmap = {k: (vt, vs, ve, v) for k, vt, _vto, vs, ve, v in ovals}
            if (
                fmap.get("UIRed", (None,))[0] == 6
                and fmap.get("UIGreen", (None,))[0] == 6
                and fmap.get("UIBlue", (None,))[0] == 6
                and float(fmap["UIRed"][3]) > 0.95
                and float(fmap["UIGreen"][3]) > 0.95
                and float(fmap["UIBlue"][3]) > 0.95
            ):
                struct.pack_into("<f", buf, fmap["UIRed"][1], rgb[0])
                struct.pack_into("<f", buf, fmap["UIGreen"][1], rgb[1])
                struct.pack_into("<f", buf, fmap["UIBlue"][1], rgb[2])
                nsrgb = fmap.get("NSRGB")
                if nsrgb and nsrgb[0] == 8 and nsrgb[3] == b"1 1 1":
                    buf[nsrgb[1]:nsrgb[2]] = b"0 0 0"
                patched_bg_color = True

    if not patched_bg_color or (require_launch_bg and not patched_bg_img):
        raise ValueError("Storyboard nib did not match expected white background layout")
    return bytes(buf)


def clone_zipinfo(src: zipfile.ZipInfo, compress_type: int | None = None) -> zipfile.ZipInfo:
    zi = zipfile.ZipInfo(filename=src.filename, date_time=src.date_time)
    zi.compress_type = src.compress_type if compress_type is None else compress_type
    zi.external_attr = src.external_attr
    zi.internal_attr = src.internal_attr
    zi.create_system = src.create_system
    zi.flag_bits = src.flag_bits & ~0x08  # clear streaming data descriptor bit when writing bytes
    return zi


def patch_ipa(
    ipa_in: Path,
    dylib_path: Path,
    ipa_out: Path,
    team_id: str | None = None,
    strip_plugins: bool = False,
    keep_signature: bool = False,
    dark_splash: bool = False,
) -> None:
    if not ipa_in.is_file():
        raise FileNotFoundError(f"IPA not found: {ipa_in}")
    if not dylib_path.is_file():
        raise FileNotFoundError(f"Dylib not found: {dylib_path}")

    dylib_bytes = dylib_path.read_bytes()
    if len(dylib_bytes) < 32 or struct.unpack_from("<I", dylib_bytes, 0)[0] != MH_MAGIC_64:
        raise ValueError(f"{dylib_path} does not look like a 64-bit arm64 Mach-O .dylib")

    if team_id is not None:
        team_id = team_id.strip().upper()
        if not re.fullmatch(r"[A-Z0-9]{10}", team_id):
            raise ValueError(f"--team-id must be exactly 10 alphanumeric characters (got '{team_id}')")

    with zipfile.ZipFile(ipa_in, "r") as zin:
        infos = zin.infolist()
        names = [i.filename for i in infos]

        app_dirs = sorted(
            {
                n.split("/")[1]
                for n in names
                if n.startswith("Payload/") and len(n.split("/")) > 2 and n.split("/")[1].endswith(".app")
            }
        )
        if not app_dirs:
            raise ValueError("Could not find Payload/*.app inside the IPA")
        app_prefix = f"Payload/{app_dirs[0]}/"
        print(f"[*] App bundle: {app_prefix}")

        info_plist_path = app_prefix + "Info.plist"
        info = plistlib.loads(zin.read(info_plist_path))
        exec_name = info.get("CFBundleExecutable")
        if not exec_name:
            raise ValueError("CFBundleExecutable missing in Info.plist")
        exec_path = app_prefix + exec_name
        bundle_id = info.get("CFBundleIdentifier", "?")
        version = info.get("CFBundleShortVersionString", "?")
        print(f"[*] Target: {bundle_id} v{version} (executable: {exec_name})")

        # Patch Info.plist
        if info.get("FLTDisablePartialRepaint") is not True:
            info["FLTDisablePartialRepaint"] = True
            print("  [+] Set Info.plist -> FLTDisablePartialRepaint = true")
        else:
            print("  [=] Info.plist already has FLTDisablePartialRepaint = true")
        patched_info_bytes = plistlib.dumps(info, fmt=plistlib.FMT_BINARY)

        # Patch main Mach-O executable
        exec_bytes = zin.read(exec_path)
        patched_exec_bytes = inject_load_dylib(exec_bytes, DYLIB_LOAD_PATH)

        target_dylib_zip_path = app_prefix + "Frameworks/MTSDarkMode.dylib"
        sig_prefix = app_prefix + "_CodeSignature/"
        plugins_prefix = app_prefix + "PlugIns/"
        env_prod_path = app_prefix + "Frameworks/App.framework/flutter_assets/environment/.env.prod"
        xcconfig_path = app_prefix + "Config.xcconfig"
        launch_nib_path = app_prefix + "Base.lproj/LaunchScreen.storyboardc/01J-lp-oVM-view-Ze5-6b-2t3.nib"
        main_nib_path = app_prefix + "Base.lproj/Main.storyboardc/BYZ-38-t0r-view-8bC-Xf-vdC.nib"

        ipa_out.parent.mkdir(parents=True, exist_ok=True)
        with zipfile.ZipFile(ipa_out, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as zout:
            for zi in infos:
                name = zi.filename

                # Drop stale signature of the modified main bundle so signers re-sign cleanly
                if not keep_signature and name.startswith(sig_prefix):
                    continue

                # Optionally drop app extensions (widgets/push) for free Apple ID sideloading
                if strip_plugins and name.startswith(plugins_prefix):
                    continue

                # Overwrite existing MTSDarkMode.dylib if re-patching
                if name == target_dylib_zip_path:
                    continue

                if name.endswith("/"):
                    zout.writestr(clone_zipinfo(zi, zipfile.ZIP_STORED), b"")
                    continue

                data = zin.read(name)

                if name == info_plist_path:
                    data = patched_info_bytes
                elif name == exec_path:
                    data = patched_exec_bytes
                elif dark_splash and name == launch_nib_path:
                    data = patch_nib_white_bg(data, require_launch_bg=True)
                    print("  [+] Patched static LaunchScreen nib to dark Graphite (#101011)")
                elif dark_splash and name == main_nib_path:
                    data = patch_nib_white_bg(data, require_launch_bg=False)
                    print("  [+] Patched Main.storyboardc nib background to dark Graphite (#101011)")
                elif team_id and name in (env_prod_path, xcconfig_path):
                    text = data.decode("utf-8")
                    if ORIG_TEAM_ID in text:
                        text = text.replace(ORIG_TEAM_ID, team_id)
                        data = text.encode("utf-8")
                        print(f"  [+] Updated Team ID {ORIG_TEAM_ID} -> {team_id} in {name[len(app_prefix):]}")

                zout.writestr(clone_zipinfo(zi), data)

            # Write Frameworks/MTSDarkMode.dylib with 0755 Unix permissions
            dzi = zipfile.ZipInfo(target_dylib_zip_path)
            dzi.compress_type = zipfile.ZIP_DEFLATED
            dzi.create_system = 3  # Unix
            dzi.external_attr = (0o100755 & 0xFFFF) << 16
            zout.writestr(dzi, dylib_bytes)
            print(f"  [+] Added {target_dylib_zip_path} ({len(dylib_bytes):,} bytes, mode 0755)")

    if strip_plugins:
        print("  [+] Stripped PlugIns/ extensions (for free Apple ID sideloading)")
    if not keep_signature:
        print("  [+] Removed stale main _CodeSignature/ (ready for re-signing / TrollStore)")
    print(f"[✓] Saved patched IPA: {ipa_out} ({ipa_out.stat().st_size / (1024*1024):.2f} MB)")
    print("[!] Next step: sign & install with TrollStore, Sideloadly, ESign, Feather, or AltStore.")


def main() -> int:
    ap = argparse.ArgumentParser(description="Patch Мой МТС (Беларусь) .ipa with MTSDarkMode.dylib")
    ap.add_argument("ipa", type=Path, help="Path to decrypted input .ipa")
    ap.add_argument("dylib", type=Path, help="Path to compiled arm64 MTSDarkMode.dylib")
    ap.add_argument("-o", "--output", type=Path, default=None, help="Output .ipa path")
    ap.add_argument(
        "--team-id",
        type=str,
        default=None,
        help="Optional 10-char Apple Team ID to replace STORAGE_ACCESS_GROUP prefix in config files "
             "(DO NOT use for TrollStore)",
    )
    ap.add_argument(
        "--strip-plugins",
        action="store_true",
        help="Remove Widgets & NotificationService extensions (helpful for free 7-day Apple IDs)",
    )
    ap.add_argument(
        "--keep-signature",
        action="store_true",
        help="Keep original _CodeSignature folder instead of removing it",
    )
    ap.add_argument(
        "--dark-splash",
        action="store_true",
        help="Also patch static LaunchScreen.storyboardc nib to dark (#101011) to remove the initial ~0.3s iOS SpringBoard white snapshot",
    )
    args = ap.parse_args()

    out = args.output
    if out is None:
        out = args.ipa.with_name(args.ipa.stem + "_DarkMode.ipa")

    try:
        patch_ipa(
            ipa_in=args.ipa,
            dylib_path=args.dylib,
            ipa_out=out,
            team_id=args.team_id,
            strip_plugins=args.strip_plugins,
            keep_signature=args.keep_signature,
            dark_splash=args.dark_splash,
        )
    except Exception as exc:
        print(f"[✗] Error: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
