"""Fetches the WebView2 SDK for the app's own windows (the profile settings,
the launch picker): Microsoft's NuGet package Microsoft.Web.WebView2,
checked against the SHA-256 below, from which come WebView2.h (to build
against) and WebView2Loader.dll (loaded at run time, beside
bromure-browser.exe; it finds the Evergreen WebView2 runtime Windows 11
ships).

  python -I win/ACWindows/scripts/fetch-webview2.py <destination directory>

<destination>/include/WebView2*.h, <destination>/bin/WebView2Loader.dll
"""
import hashlib, io, os, sys, urllib.request, zipfile

VERSION = "1.0.4314.35"
SHA256 = "90778deb1b77e36292828b4b5833c9255c27533f40e0ddd55891ae718944edc4"
URL = f"https://api.nuget.org/v3-flatcontainer/microsoft.web.webview2/{VERSION}/microsoft.web.webview2.{VERSION}.nupkg"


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
        sys.exit(f"fetch-webview2: SHA-256 mismatch ({got})")
    z = zipfile.ZipFile(io.BytesIO(data))
    os.makedirs(os.path.join(dest, "include"), exist_ok=True)
    os.makedirs(os.path.join(dest, "bin"), exist_ok=True)
    for name in z.namelist():
        base = os.path.basename(name)
        if name.startswith("build/native/include/") and base.endswith(".h"):
            out = os.path.join(dest, "include", base)
        elif name == "build/native/x64/WebView2Loader.dll":
            out = os.path.join(dest, "bin", base)
        elif name == "LICENSE.txt":
            out = os.path.join(dest, "LICENSE-webview2.txt")
        else:
            continue
        with open(out, "wb") as f:
            f.write(z.read(name))
    with open(stamp, "w") as f:
        f.write(VERSION + "\n")
    print(f"webview2 {VERSION} in {dest}")


if __name__ == "__main__":
    main()
