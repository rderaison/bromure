"""Fetches ONNX Runtime for the camera's face swap (macOS links Microsoft's
ONNX Runtime too, through its Swift bindings): Microsoft's NuGet package
Microsoft.ML.OnnxRuntime, checked against the SHA-256 below, from which
come the C API's headers (to build against) and the native DLLs (loaded at
run time, beside bromure-browser.exe: without them face swap is off).

  python -I win/ACWindows/scripts/fetch-onnxruntime.py <destination directory>

<destination>/include/onnxruntime_*.h, <destination>/bin/onnxruntime*.dll
"""
import hashlib, io, os, sys, urllib.request, zipfile

VERSION = "1.32.0"
SHA256 = "a9150bc2992cbbb6722070da9910e1ffa989a8bfc67bdd5bb8e745ca755641db"
URL = f"https://api.nuget.org/v3-flatcontainer/microsoft.ml.onnxruntime/{VERSION}/microsoft.ml.onnxruntime.{VERSION}.nupkg"
DLLS = {"onnxruntime.dll", "onnxruntime_providers_shared.dll"}


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    dest = sys.argv[1]
    stamp = os.path.join(dest, "version")
    if os.path.isfile(stamp) and open(stamp).read().strip() == VERSION:
        return
    with urllib.request.urlopen(URL) as r:
        data = r.read()
    got = hashlib.sha256(data).hexdigest()
    if got != SHA256:
        sys.exit(f"fetch-onnxruntime: SHA-256 mismatch ({got})")
    z = zipfile.ZipFile(io.BytesIO(data))
    os.makedirs(os.path.join(dest, "include"), exist_ok=True)
    os.makedirs(os.path.join(dest, "bin"), exist_ok=True)
    for name in z.namelist():
        base = os.path.basename(name)
        if name.startswith("build/native/include/") and base.endswith(".h"):
            out = os.path.join(dest, "include", base)
        elif name.startswith("runtimes/win-x64/native/") and base in DLLS:
            out = os.path.join(dest, "bin", base)
        elif name == "LICENSE":
            out = os.path.join(dest, "LICENSE-onnxruntime.txt")
        else:
            continue
        with open(out, "wb") as f:
            f.write(z.read(name))
    with open(stamp, "w") as f:
        f.write(VERSION + "\n")
    print(f"onnxruntime {VERSION} in {dest}")


if __name__ == "__main__":
    main()
