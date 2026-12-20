#!/usr/bin/env python3
"""Cross-checks Swift-ZIP with Python's zipfile and, where installed, Info-ZIP.

    interop.py make  DIR   writes archives from other tools into DIR/foreign
    interop.py check DIR   verifies the archives Swift wrote into DIR/swift

Each foreign archive gets DIR/foreign/NAME.json with the expected entries;
the Swift test writes DIR/swift/NAME.json next to each of its archives.
"""
import base64, io, json, os, shutil, subprocess, sys, zipfile

TEXT = ("Swift-ZIP interop äöü\n" * 300).encode()
ENTRIES = {"mimetype": b"application/epub+zip", "Kapitel/Übersicht.txt": TEXT, "leer.txt": b""}


class Unseekable(io.RawIOBase):
    """A stream zipfile can't seek in, so it writes data descriptors."""
    def __init__(self, target): self.target = target
    def writable(self): return True
    def write(self, b): return self.target.write(b)


def write(path, method, stream=False, comment=b""):
    buffer = io.BytesIO()
    with zipfile.ZipFile(Unseekable(buffer) if stream else buffer, "w", method) as archive:
        archive.comment = comment
        for name, data in ENTRIES.items():
            archive.writestr(zipfile.ZipInfo(name, (2026, 12, 20, 12, 0, 0)), data,
                             compress_type=zipfile.ZIP_STORED if name == "mimetype" else method)
    with open(path, "wb") as f: f.write(buffer.getvalue())
    manifest = {name: base64.b64encode(data).decode() for name, data in ENTRIES.items()}
    with open(path[:-4] + ".json", "w") as f: json.dump(manifest, f, ensure_ascii=False)


def make(root):
    out = os.path.join(root, "foreign")
    os.makedirs(out, exist_ok=True)
    write(os.path.join(out, "python-stored.zip"), zipfile.ZIP_STORED)
    write(os.path.join(out, "python-deflate.zip"), zipfile.ZIP_DEFLATED)
    write(os.path.join(out, "python-stream.zip"), zipfile.ZIP_DEFLATED, stream=True)
    write(os.path.join(out, "python-comment.zip"), zipfile.ZIP_DEFLATED, comment=b"archive comment")
    if shutil.which("zip"):
        source = os.path.join(root, "zip-source")
        for name, data in ENTRIES.items():
            os.makedirs(os.path.dirname(os.path.join(source, name)) or source, exist_ok=True)
            with open(os.path.join(source, name), "wb") as f: f.write(data)
        target = os.path.join(out, "infozip.zip")
        subprocess.run(["zip", "-q", "-X", "-r", target, "."], cwd=source, check=True)
        manifest = {name: base64.b64encode(data).decode() for name, data in ENTRIES.items()}
        manifest["Kapitel/"] = None
        with open(target[:-4] + ".json", "w") as f: json.dump(manifest, f, ensure_ascii=False)
    print("made", sorted(os.listdir(out)))


def check(root):
    folder = os.path.join(root, "swift")
    archives = sorted(n for n in os.listdir(folder) if n.endswith(".zip"))
    assert archives, "no Swift archives"
    for name in archives:
        path = os.path.join(folder, name)
        with open(path[:-4] + ".json") as f: expected = json.load(f)
        with zipfile.ZipFile(path) as archive:
            assert archive.testzip() is None, f"{name}: CRC failure"
            names = archive.namelist()
            assert names == list(expected), f"{name}: {names} != {list(expected)}"
            for entry, data in expected.items():
                assert archive.read(entry) == base64.b64decode(data), f"{name}: {entry} differs"
        if shutil.which("unzip"):
            subprocess.run(["unzip", "-tq", path], check=True, stdout=subprocess.DEVNULL)
        print("ok", name, os.path.getsize(path), "bytes")


if __name__ == "__main__":
    {"make": make, "check": check}[sys.argv[1]](sys.argv[2])
