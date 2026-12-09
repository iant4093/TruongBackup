#!/usr/bin/env python3
"""Expand Git LFS pointer files inside a zip produced by `git archive`.

Usage: expand_lfs_zip.py <zip-path> <lfs-objects-dir>

git archive writes LFS pointer text instead of the real binaries. For
each entry whose contents are an LFS pointer (`version
https://git-lfs.github.com/spec/v1` + `oid sha256:...`), replace the
entry bytes with the object from the mirror's LFS store
(<lfs-objects-dir>/<oid[0:2]>/<oid[2:4]>/<oid>) when present. Entries
without a matching object are left unchanged. The zip is rewritten
in place via a same-directory temp file.
"""

import os
import re
import sys
import tempfile
import zipfile

POINTER_RE = re.compile(rb"^version https://git-lfs\.github\.com/spec/v1\r?\noid sha256:([0-9a-f]{64})", re.M)


def main() -> int:
    if len(sys.argv) != 3:
        print("usage: expand_lfs_zip.py <zip-path> <lfs-objects-dir>", file=sys.stderr)
        return 2
    zip_path, objects_dir = sys.argv[1], sys.argv[2]

    with zipfile.ZipFile(zip_path, "r") as zin:
        infos = zin.infolist()
        payloads = []
        changed = False
        for info in infos:
            data = zin.read(info.filename)
            match = POINTER_RE.match(data)
            if match:
                oid = match.group(1).decode("ascii")
                obj = os.path.join(objects_dir, oid[0:2], oid[2:4], oid)
                if os.path.isfile(obj):
                    with open(obj, "rb") as fh:
                        data = fh.read()
                    changed = True
            payloads.append((info, data))

    if not changed:
        return 0

    directory = os.path.dirname(os.path.abspath(zip_path))
    fd, tmp_path = tempfile.mkstemp(dir=directory, suffix=".zip.tmp")
    os.close(fd)
    try:
        with zipfile.ZipFile(tmp_path, "w", zipfile.ZIP_DEFLATED) as zout:
            for info, data in payloads:
                info.file_size = len(data)
                info.compress_size = 0
                zout.writestr(info, data)
        os.replace(tmp_path, zip_path)
    except BaseException:
        if os.path.exists(tmp_path):
            os.unlink(tmp_path)
        raise
    return 0


if __name__ == "__main__":
    sys.exit(main())
