#!/usr/bin/env python3
"""Minimal EROFS reader: walk tree, return {path: (mode,uid,gid,selinux_label)}."""
import struct, sys

PREFIX = {1: b'user.', 2: b'system.posix_acl_access', 3: b'system.posix_acl_default',
          4: b'trusted.', 5: b'lustre.', 6: b'security.'}

class Erofs:
    def __init__(self, path):
        self.f = open(path, 'rb')
        self.f.seek(1024)
        sb = self.f.read(128)
        magic, = struct.unpack_from('<I', sb, 0)
        assert magic == 0xE0F5E1E2, hex(magic)
        self.blkszbits = sb[12]
        self.blksz = 1 << self.blkszbits
        self.root_nid, = struct.unpack_from('<H', sb, 14)
        self.meta_blkaddr, = struct.unpack_from('<I', sb, 40)
        self.xattr_blkaddr, = struct.unpack_from('<I', sb, 44)
        self.xattr_prefix_count = sb[83]
        self.xattr_prefix_start, = struct.unpack_from('<I', sb, 84)
        self.long_prefixes = {}
        if self.xattr_prefix_count:
            # long prefixes live right after the superblock ext slots area:
            # xattr_prefix_start is byte offset from superblock start (1024)
            self.f.seek(1024 + self.xattr_prefix_start)
            data = self.f.read(4096)
            off = 0
            for i in range(self.xattr_prefix_count):
                base_index = data[off]
                plen, = struct.unpack_from('<H', data, off + 1)
                name = data[off + 3:off + 3 + plen]
                self.long_prefixes[128 + i] = PREFIX.get(base_index, b'') + name
                off += 3 + plen
                off = (off + 3) & ~3

    def read(self, off, n):
        self.f.seek(off)
        return self.f.read(n)

    def inode(self, nid):
        loc = self.meta_blkaddr * self.blksz + nid * 32
        buf = self.read(loc, 64)
        fmt, icount, mode = struct.unpack_from('<HHH', buf, 0)
        version = fmt & 1
        layout = (fmt >> 1) & 7
        if version == 1:
            isize = 64
            size, = struct.unpack_from('<Q', buf, 8)
            blkaddr, = struct.unpack_from('<I', buf, 16)
            uid, gid = struct.unpack_from('<II', buf, 24)
        else:
            isize = 32
            size, = struct.unpack_from('<I', buf, 8)
            blkaddr, = struct.unpack_from('<I', buf, 16)
            uid, gid = struct.unpack_from('<HH', buf, 24)
        xsize = 0 if icount == 0 else 12 + 4 * (icount - 1)
        return dict(loc=loc, isize=isize, layout=layout, mode=mode, size=size,
                    blkaddr=blkaddr, uid=uid, gid=gid, xsize=xsize)

    def _entry(self, data, off):
        name_len = data[off]
        name_index = data[off + 1]
        value_size, = struct.unpack_from('<H', data, off + 2)
        name = data[off + 4:off + 4 + name_len]
        value = data[off + 4 + name_len:off + 4 + name_len + value_size]
        prefix = self.long_prefixes.get(name_index, PREFIX.get(name_index, b'?'))
        total = (4 + name_len + value_size + 3) & ~3
        return prefix + name, value, total

    def xattrs(self, ino):
        out = {}
        if ino['xsize'] == 0:
            return out
        body = self.read(ino['loc'] + ino['isize'], ino['xsize'])
        shared_count = body[4]
        off = 12
        ids = []
        for _ in range(shared_count):
            i, = struct.unpack_from('<I', body, off)
            ids.append(i)
            off += 4
        for i in ids:
            soff = self.xattr_blkaddr * self.blksz + i * 4
            data = self.read(soff, 1024)
            name, value, _ = self._entry(data, 0)
            out[name] = value
        while off < ino['xsize']:
            if off + 4 > len(body):
                break
            name, value, total = self._entry(body, off)
            if total == 0:
                break
            out[name] = value
            off += total
        return out

    def dir_data(self, ino):
        size = ino['size']
        if ino['layout'] == 0:  # flat plain
            return self.read(ino['blkaddr'] * self.blksz, size)
        if ino['layout'] == 2:  # flat inline
            tail_off = ino['loc'] + ino['isize'] + ino['xsize']
            if size < self.blksz:
                return self.read(tail_off, size)
            full = size // self.blksz
            data = self.read(ino['blkaddr'] * self.blksz, full * self.blksz)
            tail = size - full * self.blksz
            if tail:
                data += self.read(tail_off, tail)
            return data
        raise ValueError(f"dir layout {ino['layout']} unsupported")

    def walk(self):
        result = {}
        stack = [('', self.root_nid)]
        while stack:
            path, nid = stack.pop()
            ino = self.inode(nid)
            xa = self.xattrs(ino)
            label = xa.get(b'security.selinux', b'').rstrip(b'\x00').decode(errors='replace')
            result[path or '/'] = (ino['mode'], ino['uid'], ino['gid'], label)
            if (ino['mode'] & 0o170000) == 0o040000:
                data = self.dir_data(ino)
                # parse per block
                for boff in range(0, len(data), self.blksz):
                    block = data[boff:boff + self.blksz]
                    if len(block) < 12:
                        continue
                    first_nameoff, = struct.unpack_from('<H', block, 8)
                    n = first_nameoff // 12
                    for i in range(n):
                        cnid, nameoff = struct.unpack_from('<QH', block, i * 12)
                        end = (struct.unpack_from('<H', block, (i + 1) * 12 + 8)[0]
                               if i + 1 < n else min(len(block), ino['size'] - boff))
                        name = block[nameoff:end].rstrip(b'\x00').decode(errors='replace')
                        if name in ('.', '..'):
                            continue
                        stack.append((path + '/' + name, cnid))
        return result

if __name__ == '__main__':
    e = Erofs(sys.argv[1])
    print(f"root_nid={e.root_nid} meta={e.meta_blkaddr} xattr_blk={e.xattr_blkaddr} long_prefixes={e.long_prefixes}")
    r = e.walk()
    print(f"entries: {len(r)}")
    for p in sys.argv[2:]:
        print(p, r.get(p))
    nolabel = [p for p, v in r.items() if not v[3]]
    print(f"no-label entries: {len(nolabel)}", nolabel[:10])
