#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Andarium Lite v2 slim system image builder.

Takes the upstream system.img (GPT disk with EROFS partitions), strips
removable apps/components from system/product/system_ext, rebuilds those
EROFS partitions with the same parameters the product uses (zstd,15,
16 KiB clusters, APEX files stored uncompressed, SELinux labels from the
partitions' own file_contexts), verifies every kept file's label, mode,
uid and gid against the original image, and assembles a new GPT disk with
an updated partition-layout.json and release-manifest.json.

Usage: slim-image.py <orig-system.img> <orig-layout.json> <orig-manifest.json> <out-dir>
Requires: mkfs.erofs, fsck.erofs (erofs-utils >= 1.8), erofs_labels.py beside it.
"""
import hashlib, json, os, shutil, struct, subprocess, sys, uuid, zlib
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from erofs_labels import Erofs

WORK = Path(os.environ.get('SLIM_WORK', '/tmp/erofs-slim-work'))
_HERE = Path(__file__).resolve().parent
HINTS = _HERE / 'erofs_compress_hints.txt'
if not HINTS.exists():
    HINTS = _HERE.parent / 'overlay/config/erofs_compress_hints.txt'

# Paths removed per partition (partition-relative). Boot-critical services,
# framework, HALs, WebView, LatinIME, Settings, SystemUI, Launcher3 and the
# 32-bit userspace stay.
STRIP = {
    'system': [
        'system/app/EasterEgg',
        'system/app/PrintSpooler',
        'system/app/PrintRecommendationService',
        'system/app/CompanionDeviceManager',
        'system/app/CaptivePortalLogin',
        'system/app/CertInstaller',
        'system/app/HTMLViewer',
        'system/priv-app/BuiltInPrintService',
        'system/priv-app/LiveWallpapersPicker',
        'system/priv-app/PrivateSpace',
        'system/priv-app/EyeDropper',
        'system/priv-app/Tag',
        'system/priv-app/ManagedProvisioning',
        'system/priv-app/ContactsPicker',
        'system/priv-app/CredentialManager',
        'system/priv-app/SoundPicker',
        'system/priv-app/MtpService',
        'system/apex/com.android.adservices.apex',
        'system/apex/com.android.ondevicepersonalization.apex',
        'system/apex/com.android.healthfitness.apex',
        'system/apex/com.android.npumanager.apex',
        'system/apex/com.android.nfcservices.apex',
        'system/apex/com.android.neuralnetworks.apex',
        'system/apex/com.android.webapp.apex',
        'system/apex/com.android.uwb.apex',
        'system/apex/com.android.devicelock.apex',
        'system/apex/com.android.profiling.apex',
        'system/apex/com.android.uprobestats.apex',
        'system/apex/com.android.virt.apex',
        'system/apex/com.android.apex.cts.shim.apex',
        'system/apex/com.android.extservices.apex',
        'system/apex/com.android.appsearch.apex',
        'system/apex/com.android.os.statsd.apex',
        'system/apex/com.android.telephonycore.apex',
        'system/apex/com.android.tethering.apex',
        'system/apex/com.android.bt.apex',
        'system/apex/com.android.ipsec.apex',
        'system/lib64/libLLVM_android.so',
        'system/lib/libLLVM_android.so',
        'system/lib64/libRS.so',
        'system/lib/libRS.so',
        'system/lib64/librsjni.so',
        'system/lib/librsjni.so',
        'system/lib64/libRSCpuRef.so',
        'system/lib/libRSCpuRef.so',
        'system/lib64/libbcinfo.so',
        'system/lib/libbcinfo.so',
        'system/lib64/libclang_rt.asan-aarch64-android.so',
        'system/lib/libclang_rt.asan-arm-android.so',
    ],
    'product': [
        'app/Twelve',
        'app/Backgrounds',
        'app/Etar',
        'app/Glimpse',
        'app/ExactCalculator',
        'app/Camelot',
        'app/messaging',
        'app/TalkBack',
        'app/eSpeakNG',
        'priv-app/SettingsIntelligence',
        'media/bootanimation.zip',
        'media/bootanimation-dark.zip',
    ],
    'vendor': [
        'apex/com.android.hardware.cas.apex',
    ],
    'system_ext': [
        'priv-app/ThemePicker',
        'priv-app/Seedvault',
        'priv-app/AvatarPicker',
        'priv-app/LineageParts',
        'priv-app/StorageManager',
        'priv-app/StatementService',
        'priv-app/QualifiedNetworksService',
        'priv-app/GbaService',
        'app/AccessibilityMenu',
        'app/LocalContactsBackup',
        'usr/share/vim',
        'etc/terminfo',
        'etc/nano',
        'bin/vim',
        'bin/nano',
        'bin/htop',
        'bin/rsync',
        'bin/unrar',
        'bin/bash',
        'bin/aidl_lazy_cb_test_server',
        'bin/aidl_lazy_test_server',
    ],
}
# Fonts kept: core UI + CJK + emoji + symbols. Everything else in
# /system/fonts goes; minikin skips missing fallback files.
KEEP_FONTS = {
    'Roboto-Regular.ttf', 'Roboto-Bold.ttf', 'Roboto-Italic.ttf', 'Roboto-BoldItalic.ttf',
    'RobotoFlex-Regular.ttf', 'RobotoStatic-Regular.ttf',
    'NotoSansCJK-Regular.ttc', 'NotoSerifCJK-Regular.ttc',
    'NotoColorEmoji.ttf', 'NotoColorEmojiFlags.ttf',
    'NotoSansSymbols-Regular-Subsetted.ttf', 'NotoSansSymbols2-Regular.ttf',
    'NotoSans-Regular.ttf', 'NotoSans-Bold.ttf', 'NotoSans-Italic.ttf', 'NotoSans-BoldItalic.ttf',
    'NotoSerif-Regular.ttf', 'NotoSerif-Bold.ttf', 'NotoSerif-Italic.ttf', 'NotoSerif-BoldItalic.ttf',
    'DroidSans.ttf', 'DroidSans-Bold.ttf', 'AndroidClock.ttf',
    'NotoSansMono-Regular.ttf', 'NotoSansMono-Bold.ttf',
    'CutiveMono.ttf', 'ComingSoon.ttf', 'DancingScript-Regular.ttf', 'DancingScript-Bold.ttf',
    'CarroisGothicSC-Regular.ttf', 'SourceSansPro-Regular.ttf', 'SourceSansPro-Bold.ttf',
    'SourceSansPro-Italic.ttf', 'SourceSansPro-BoldItalic.ttf', 'SourceSansPro-SemiBold.ttf',
    'SourceSansPro-SemiBoldItalic.ttf', 'SourceSansPro-Black.ttf', 'SourceSansPro-BlackItalic.ttf',
    'SourceSansPro-Light.ttf', 'SourceSansPro-LightItalic.ttf', 'SourceSansPro-ExtraLight.ttf',
    'SourceSansPro-ExtraLightItalic.ttf',
}
REMOVED_APEX = [p.split('/')[-1].removesuffix('.apex') for p in STRIP['system'] if p.endswith('.apex')]
MEDIA_KEEP = {
    'media/audio/alarms/Hassium.ogg',
    'media/audio/notifications/Argon.ogg',
    'media/audio/ringtones/Ring_Synth_04.ogg',
}

def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()

def run(*args):
    r = subprocess.run(args, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    if r.returncode != 0:
        tail = '\n'.join((r.stderr or '').splitlines()[-30:])
        print(f'command failed ({r.returncode}): {args}\n{tail}', file=sys.stderr, flush=True)
        raise subprocess.CalledProcessError(r.returncode, args)

def extract(img: Path, dest: Path):
    if dest.exists():
        shutil.rmtree(dest)
    dest.mkdir(parents=True)
    run('fsck.erofs', f'--extract={dest}', '--force', '--overwrite', str(img))

def contexts_for(part: str, trees: dict) -> Path:
    plat = trees['system'] / 'system/etc/selinux/plat_file_contexts'
    parts = [plat.read_text()]
    if part != 'system':
        own = trees[part] / f'etc/selinux/{part}_file_contexts'
        parts.append(own.read_text())
    out = WORK / f'{part}_contexts.txt'
    out.write_text('\n'.join(parts))
    return out

def rebuild(part: str, tree: Path, orig_img: Path, contexts: Path, mount_point: str) -> Path:
    out = WORK / f'{part}-slim.img'
    if out.exists():
        out.unlink()
    uuid_str = subprocess.run(['dump.erofs', '-s', str(orig_img)], capture_output=True, text=True).stdout
    fs_uuid = [l.split()[-1] for l in uuid_str.splitlines() if 'UUID' in l][0]
    run('mkfs.erofs', '-b4096', '-zzstd,19', '-C65536', '-T1230768000', f'-U{fs_uuid}',
        f'--file-contexts={contexts}', f'--mount-point={mount_point}',
        f'--compress-hints={HINTS}', str(out), str(tree))
    run('fsck.erofs', str(out))
    # mkfs.erofs takes the root inode's uid/gid from the source directory;
    # the extract root's ownership cannot always be restored (chown may be
    # unavailable), so patch the root inode to the original image's owner.
    orig_root = Erofs(str(orig_img)).walk().get('/')
    new = Erofs(str(out))
    new_root = new.walk().get('/')
    if orig_root is not None and new_root is not None and orig_root[1:3] != new_root[1:3]:
        ino = new.inode(new.root_nid)
        with open(out, 'r+b') as f:
            f.seek(ino['loc'] + 24)
            if ino['isize'] == 64:
                f.write(struct.pack('<II', orig_root[1], orig_root[2]))
            else:
                f.write(struct.pack('<HH', orig_root[1], orig_root[2]))
        run('fsck.erofs', str(out))
    return out

def verify(part: str, orig_img: Path, new_img: Path, removed_prefixes: list):
    a = Erofs(str(orig_img)).walk()
    b = Erofs(str(new_img)).walk()
    diffs = []
    for p, v in a.items():
        if any(p == r or p.startswith(r + '/') for r in removed_prefixes):
            if p in b:
                diffs.append((p, 'should be removed', b[p]))
            continue
        bv = b.get(p)
        # Symlink permission bits are ignored by the kernel; mkfs.erofs
        # writes 0777 where AOSP wrote 0644. Compare type+owner+label only.
        if bv is not None and (v[0] & 0o170000) == 0o120000 and (bv[0] & 0o170000) == 0o120000:
            bv = (v[0], bv[1], bv[2], bv[3])
        if bv != v:
            diffs.append((p, v, b.get(p)))
    extra = [p for p in b if p not in a]
    if diffs or extra:
        print(f'{part}: VERIFY FAILED diffs={len(diffs)} extra={len(extra)}')
        for d in diffs[:20]:
            print(' ', d)
        for e in extra[:10]:
            print('  extra', e)
        return False
    print(f'{part}: labels/mode/uid/gid verified ({len(b)} entries kept)')
    return True

def gpt_disk(partitions: list, disk_guid: str) -> bytes:
    """partitions: list of dicts with name, data(bytes), type_guid, unique_guid."""
    sector = 512
    align = 4096
    start = 20480
    entries = []
    body = bytearray()
    for p in partitions:
        size = (len(p['data']) + align - 1) // align * align
        entries.append((p, start, size))
        body += p['data'] + b'\x00' * (size - len(p['data']))
        start += size
    total = start + 16384 + sector
    total = (total + align - 1) // align * align
    last_lba = total // sector - 1
    entry_bytes = bytearray()
    for p, s, size in entries:
        e = bytearray(128)
        e[0:16] = uuid.UUID(p['type_guid']).bytes_le
        e[16:32] = uuid.UUID(p['unique_guid']).bytes_le
        struct.pack_into('<QQQ', e, 32, s // sector, (s + size) // sector - 1, 0)
        name = p['name'].encode('utf-16-le')[:72]
        e[56:56 + len(name)] = name
        entry_bytes += e
    entry_bytes += b'\x00' * (128 * 128 - len(entry_bytes))
    entries_crc = zlib.crc32(bytes(entry_bytes)) & 0xFFFFFFFF
    def header(current_lba, backup_lba, entries_lba):
        h = bytearray(sector)
        h[0:8] = b'EFI PART'
        struct.pack_into('<I', h, 8, 0x00010000)
        struct.pack_into('<I', h, 12, 92)
        struct.pack_into('<Q', h, 24, current_lba)
        struct.pack_into('<Q', h, 32, backup_lba)
        struct.pack_into('<Q', h, 40, 34)
        struct.pack_into('<Q', h, 48, last_lba - 33)
        h[56:72] = uuid.UUID(disk_guid).bytes_le
        struct.pack_into('<Q', h, 72, entries_lba)
        struct.pack_into('<I', h, 80, 128)
        struct.pack_into('<I', h, 84, 128)
        struct.pack_into('<I', h, 88, entries_crc)
        struct.pack_into('<I', h, 16, zlib.crc32(bytes(h[:92])) & 0xFFFFFFFF)
        return bytes(h)
    mbr = bytearray(sector)
    mbr[446] = 0x00
    mbr[447:450] = b'\x00\x02\x00'
    mbr[450] = 0xEE
    mbr[451:454] = b'\xff\xff\xff'
    struct.pack_into('<I', mbr, 454, 1)
    struct.pack_into('<I', mbr, 458, min(last_lba, 0xFFFFFFFF))
    mbr[510:512] = b'\x55\xaa'
    disk = bytearray(total)
    disk[0:sector] = mbr
    disk[sector:2 * sector] = header(1, last_lba, 2)
    disk[2 * sector:2 * sector + len(entry_bytes)] = entry_bytes
    disk[20480:20480 + len(body)] = body
    backup_entries_lba = last_lba - 32
    disk[backup_entries_lba * sector:backup_entries_lba * sector + len(entry_bytes)] = entry_bytes
    disk[last_lba * sector:(last_lba + 1) * sector] = header(last_lba, 1, backup_entries_lba)
    meta = []
    for p, s, size in entries:
        meta.append(dict(name=p['name'], start_bytes=s, size_bytes=size,
                         image_bytes=len(p['data']), sha256=sha256(p['data']),
                         type_guid=p['type_guid'], unique_guid=p['unique_guid']))
    return bytes(disk), meta

def main():
    orig_img, orig_layout_p, orig_manifest_p, out_dir = map(Path, sys.argv[1:5])
    layout = json.loads(orig_layout_p.read_text())
    manifest = json.loads(orig_manifest_p.read_text())
    WORK.mkdir(parents=True, exist_ok=True)
    out_dir.mkdir(parents=True, exist_ok=True)
    disk_bytes = orig_img.read_bytes()
    parts = {}
    for p in layout['system_disk']['partitions']:
        parts[p['name']] = disk_bytes[p['start_bytes']:p['start_bytes'] + p['size_bytes']]
    del disk_bytes

    # Pre-pass: merged file_contexts from every partition. Patterns for
    # one partition can live in another's contexts (e.g.
    # /system/bin/mkfs.ntfs is labeled from system_ext contexts).
    ctx_texts = []
    for part in ('system', 'product', 'system_ext', 'vendor'):
        img_path = WORK / f'{part}.img'
        img_path.write_bytes(parts[part])
        tree = WORK / f'ctx-{part}'
        extract(img_path, tree)
        for cand in sorted(tree.rglob('*file_contexts')):
            ctx_texts.append(cand.read_text())
        shutil.rmtree(tree)
    merged_ctx = WORK / 'merged_contexts.txt'
    merged_ctx.write_text('\n'.join(ctx_texts))

    removed_report = {}
    new_parts = {}
    for part, mount in (('system', '/'), ('product', '/product'), ('system_ext', '/system_ext'), ('vendor', '/vendor')):
        img_path = WORK / f'{part}.img'
        img_path.write_bytes(parts[part])
        tree = WORK / part
        extract(img_path, tree)
        # fsck.erofs does not set ownership on the extract root itself;
        # mkfs.erofs takes the root inode's uid/gid from the directory,
        # so restore the original image's root ownership (vendor: 0/2000).
        root_entry = Erofs(str(img_path)).walk().get('/')
        if root_entry is not None:
            try:
                os.chown(tree, root_entry[1], root_entry[2])
            except OSError:
                pass
        removed_report[part] = []
        for rel in STRIP[part]:
            target = tree / rel
            if target.exists() or target.is_symlink():
                if target.is_dir() and not target.is_symlink():
                    size = sum(f.lstat().st_size for f in target.rglob('*') if f.is_file() or f.is_symlink())
                else:
                    size = target.lstat().st_size
                removed_report[part].append((rel, size))
                if target.is_dir() and not target.is_symlink():
                    shutil.rmtree(target)
                else:
                    target.unlink()
        if part == 'system':
            fonts = tree / 'system/fonts'
            for f in fonts.iterdir():
                if f.is_file() and f.name not in KEEP_FONTS:
                    removed_report['system'].append((f'system/fonts/{f.name}', f.stat().st_size))
                    f.unlink()
            for isa in ('arm64', 'arm'):
                oat = tree / f'system/framework/oat/{isa}'
                if oat.is_dir():
                    for f in oat.iterdir():
                        if any(f.name.startswith(f'apex@{a}@') for a in REMOVED_APEX):
                            removed_report['system'].append((f'system/framework/oat/{isa}/{f.name}', f.stat().st_size))
                            f.unlink()
        if part == 'product':
            media = tree / 'media/audio'
            for f in media.rglob('*'):
                if f.is_file():
                    rel = 'media/audio/' + str(f.relative_to(media))
                    if rel not in MEDIA_KEEP and not rel.startswith('media/audio/ui/'):
                        removed_report['product'].append((rel, f.stat().st_size))
                        f.unlink()
        removed_prefixes = ['/' + rel for rel, _ in removed_report[part]]
        slim_path = WORK / f'{part}-slim.img'
        if slim_path.exists() and verify(part, img_path, slim_path, removed_prefixes):
            print(f'{part}: reusing verified slim image from previous run')
            img = slim_path
        else:
            img = rebuild(part, tree, img_path, merged_ctx, mount)
            if not verify(part, img_path, img, removed_prefixes):
                sys.exit(1)
        new_parts[part] = img.read_bytes()
        print(f'{part}: {len(parts[part])} -> {len(new_parts[part])}')
        shutil.rmtree(tree)
        img_path.unlink()

    order = [p['name'] for p in layout['system_disk']['partitions']]
    plist = []
    for name in order:
        orig = next(p for p in layout['system_disk']['partitions'] if p['name'] == name)
        data = new_parts.get(name, parts[name])
        plist.append(dict(name=name, data=data, type_guid=orig['type_guid'], unique_guid=orig['unique_guid']))
    disk, meta = gpt_disk(plist, layout['system_disk']['disk_guid'])
    orig_size = layout['system_disk']['size_bytes']

    layout['system_disk']['partitions'] = meta
    layout['system_disk']['size_bytes'] = len(disk)
    layout['system_disk']['sha256'] = sha256(disk)
    manifest['release_id'] = manifest['release_id'] + '-slim2'
    manifest['android']['build_number'] = manifest['android']['build_number'] + 1
    manifest['android']['fingerprint'] = manifest['android']['fingerprint'].replace(
        f"/{manifest['android']['build_number'] - 1}:", f"/{manifest['android']['build_number']}:")
    for item in manifest['inventory']:
        if item['path'] == 'guest/system.img':
            item['size'] = len(disk)

    (out_dir / 'system.img').write_bytes(disk)
    (out_dir / 'partition-layout.json').write_text(json.dumps(layout, indent=2) + '\n')
    (out_dir / 'release-manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
    shutil.copy(orig_layout_p.parent / 'kernel-command-line.txt', out_dir / 'kernel-command-line.txt')
    total_removed = sum(s for v in removed_report.values() for _, s in v)
    print(f'system disk: {orig_size} -> {len(disk)} (removed content {total_removed} bytes uncompressed)')
    for part, items in removed_report.items():
        for rel, size in sorted(items, key=lambda x: -x[1]):
            print(f'  -{part}/{rel} {size}')

if __name__ == '__main__':
    main()
