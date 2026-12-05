import sys, os
def ent(name, mode, data=b"", ino=[1]):
    ino[0]+=1
    hdr = "070701" + "".join("%08X" % v for v in [ino[0], mode, 0, 0, 1, 0, len(data), 0, 0, 0, 0, len(name)+1, 0])
    out = hdr.encode() + name.encode() + b"\0"
    out += b"\0" * ((4 - len(out) % 4) % 4)
    out += data + b"\0" * ((4 - len(data) % 4) % 4)
    return out
init = open(sys.argv[1], "rb").read()
blob = ent("dev", 0o40755) + ent("init", 0o100755, init) + ent("TRAILER!!!", 0)
open(sys.argv[2], "wb").write(blob)
