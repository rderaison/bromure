# Bromure client — web & Electron

The Bromure Agentic Coding remote client (the macOS "fat client") as one
TypeScript/React app, shipped:

- **hosted** at `https://bromure.io/client/` — reach your servers through your
  bromure.io account (WebSocket relay; SSH stays end-to-end in the browser);
- **Electron** for **Linux** and **Windows** — the same bundle, plus direct
  connections to servers by address.

What isn't (or can't be) ported is listed in [NOT_PORTED.md](NOT_PORTED.md);
how the port is organised and verified is in [PORTING.md](PORTING.md).

## Security model

- The client embeds its own SSH-2 implementation on WebCrypto
  (`src/core/ssh`): curve25519-sha256, ssh-ed25519 host keys,
  aes128/256-gcm@openssh.com — exactly what a Bromure server speaks.
- The device's Ed25519 key is generated **non-extractable** and stored in
  IndexedDB; script can sign with it, nothing can read it out.
- Host keys are pinned on first use (SHA256 fingerprint shown), and a changed
  key is a loud, explicit decision — as in the macOS client.
- bromure.io only relays opaque bytes for peer connections (`/v1/connections/:id/relay`);
  it never sees keys or plaintext.
- The hosted app's bromure.io device identity is an **httpOnly cookie** the page
  can't read (a device credential can publish an authorized SSH key, so it must
  not be reachable by script); mutating calls carry a CSRF token; the identity
  lapses after 24 h without the page on screen (heartbeat while visible). The
  desktop app keeps a bearer token in its own profile.

## Build

```bash
node ../tools/check-release-age.mjs --min-hours 12 package-lock.json && npm ci   # as CI does
npm run build             # → dist/ (relative asset URLs: what Electron loads)
npm run build:web         # → dist-web/ (absolute /client/ asset URLs: the hosted app)
npm run build:hosted      # → bromure-client-web.tgz of dist-web/
npm run package:linux     # → out/bromure-client_<ver>_{amd64,arm64}.deb + out/bromure-client-<ver>-linux-{x64,arm64}.tar.gz
npm run package:win       # → out/Bromure Client-win32-{x64,arm64}(.zip) — also runs on Windows
npm run installer:win     # → out/BromureClient-<version>-{x64,arm64}-setup.exe (needs makensis: NSIS 3.08+)
scripts/installer-win.sh  # the same, Authenticode-signed when ESIGNER_* are set (macOS/Linux; Jenkinsfile.client-windows)
npm run make:icon         # regenerate build/icon.{ico,png} from Resources/BromureACIcon.icns
npm run electron          # run Electron locally
```

## Develop against a real server

```bash
./build.sh bromure-ac                        # repo root: the macOS app (the server)
web-client/scripts/demo-server.sh start      # isolated bromure-ac + demo fixture, SSH on 127.0.0.1:2399
npm run dev:relay                            # ws://127.0.0.1:5179 → TCP (stands in for bromure.io)
npm run dev                                  # http://localhost:5178/?dev=demo
web-client/scripts/capture-references.sh     # native renders → .reference/ (pixel targets)
node scripts/shot.mjs /tmp/web.png --query dev=demo   # web render at 2x
python3 scripts/compare.py .reference/x.png /tmp/web.png /tmp/cmp.png
web-client/scripts/demo-server.sh stop       # also restores the real app's preferences
```

## Verification

```bash
npm test                                     # unit tests (+ live protocol tests with BROMURE_LIVE_KEY=<jwk>)
scripts/qa-all.sh /tmp/qa                    # every surface vs the native renders, light + dark (diff table)
scripts/hosted-e2e.sh                        # hosted path end to end: sign-in → enroll → directory → grant →
                                             #   signaling → ws-relay → SSH → mirror (scripts/fake-cloud.mjs)
```
`.reference/` and `.reference-dark/` (gitignored) hold the native renders —
regenerate with `scripts/capture-references.sh` (dark: switch the demo server
with `POST 127.0.0.1:9323/debug/fatclient {"action":"appearance","mode":"dark"}`
and `REF_SUFFIX=-dark`).

Electron smoke test on a real Linux/Windows box (shot mode, unattended; a
one-time code from `bromure-ac admin code <user>` pairs and enrolls the key):
```bash
BROMURE_SHOT=/tmp/x.png BROMURE_TEST_HOST=<host> BROMURE_TEST_PORT=2222 \
BROMURE_TEST_USER=<user> BROMURE_TEST_PASSWORD=<code> xvfb-run -a ./bromure-client --no-sandbox
```

## Hosted image (bromure.io/client/)

`Jenkinsfile.client-web` (repo root) builds `web-client/ci/web/Dockerfile`,
pushes `<registry>/bromure-web-client:{latest,<sha>}` and restarts the
deployment — the registry, its credentials and the cluster objects are Jenkins
credentials (listed in the Jenkinsfile), never committed. The image is
nginx-unprivileged on **:8080** serving the bundle
under `/client/` (SPA fallback to index.html, `/client/assets/` immutable,
`/healthz`), and sets CSP, COOP and nosniff itself (`ci/web/nginx.conf`,
`ci/web/security-headers.conf`). The edge routes `path_beg /client` here and
owns `Referrer-Policy: no-referrer`. Locally:
```bash
docker buildx build --load --build-context tools=../tools --build-context widgets=../Sources/AgentCoding/Resources/vega -t bwc -f ci/web/Dockerfile . && docker run --rm -p 8080:8080 bwc   # → http://localhost:8080/client/
```

## Linux packaging

`npm run package:linux` (scripts/package-linux.mjs; no dpkg needed, also runs on macOS):

- **.deb** — `/opt/bromure-client`, `/usr/bin/bromure-client`, the
  `io.bromure.client.desktop` entry (`MimeType=x-scheme-handler/bromure-client;`)
  and its icon. postinst makes `chrome-sandbox` setuid root and, on AppArmor 4
  (Ubuntu 24.04+, which restricts unprivileged user namespaces), installs a
  `userns` profile for the app — either one alone lets the sandbox start.
  Maintainer field: `BROMURE_DEB_MAINTAINER` (default `Bromure <support@bromure.io>`).
- **tarball** — `bromure-client-<ver>-linux-<arch>/` (no space in the folder:
  xdg-open's generic fallback can't run an Exec path containing one) with a
  README-linux.txt. On first launch the app writes its own .desktop entry + icon
  into `~/.local/share` and becomes the `bromure-client://` handler
  (`registerLinuxDesktopEntry` in electron/main.ts); a .deb install owns it instead.
- **Network tunnel** (Linux): `tunnel/` is a Go program (stdlib only, static,
  cross-built for both arches by `package-linux.mjs` — Go on PATH — or by the
  CI image's Go stage). The .deb puts it in `resources/bromure-client-tunnel`
  with `bromure-client-tunnel.socket` / `@.service` (the root helper, one
  instance per tunnel) and Depends on iproute2. `cd tunnel && go test ./...`
  for its unit tests; how it works and its security model are in
  `tunnel/daemon_linux.go` and `tunnel/forwarder.go`.
- The desktop id `io.bromure.client` (package.json `desktopName`) is also the
  Wayland app_id / X11 WM_CLASS, so the window matches its launcher icon.
  Electron runs natively on Wayland in a Wayland session, X11 otherwise.

CI: `Jenkinsfile.client-linux` (repo root) builds in Docker on kube-builder-a
(`ci/linux/Dockerfile` + `build.sh`: npm ci once every pinned version is 12 h old, typecheck, tests,
packages for x64 + arm64 from one container, checks each .deb/tarball), then
apt-installs each .deb on clean `ubuntu:24.04` / `debian:12` containers and
renders it under Xvfb (`ci/linux/smoke-host.sh`), arm64 there and amd64 on
linux-kvm-amd64. With `PUSH_RELEASE` (and only when the build and every smoke
passed) it publishes the .debs to the same signed APT repository as the
bromure-ac server packages — `https://dl.bromure.io/apt`, suite
`RELEASE_CHANNEL` (stable/beta) — via `tools/apt-publish.mjs --package
bromure-client`, then reads it back with apt. A version already in the suite is
refused, so bump `package.json`'s version per release. On a desktop:
```bash
sudo install -d -m 755 /etc/apt/keyrings
curl -fsSL https://dl.bromure.io/apt/bromure-archive-keyring.gpg | sudo tee /etc/apt/keyrings/bromure.gpg >/dev/null
echo 'deb [signed-by=/etc/apt/keyrings/bromure.gpg] https://dl.bromure.io/apt stable main' | sudo tee /etc/apt/sources.list.d/bromure.list
sudo apt update && sudo apt install bromure-client
```
Locally, the same as Jenkins:
```bash
docker buildx build --load --build-context tools=../tools --build-context widgets=../Sources/AgentCoding/Resources/vega -t bcl-builder -f ci/linux/Dockerfile . && docker run --name bcl bcl-builder
docker cp bcl:/home/node/artifacts ./ci-out && docker rm bcl
sh ci/linux/smoke-host.sh ./ci-out ./ci-out/smoke      # the .deb for this machine's arch
```

## Windows updates

An installed Windows client updates itself the way Bromure Sidecar for Windows
does (`electron/updater.ts`): two minutes after start, then every 12 hours, it
reads `https://dl.bromure.io/releases-client-windows/latest.json`; when that
names a newer version it offers it, and on **Install and Restart** downloads
the installer, checks its SHA-256 against the feed and runs it silently (the
installer stops the app, replaces it and starts it again). **Bromure ▸ Check
for Updates…** asks now.

- Before it runs, the installer must carry a valid Authenticode signature by
  the publisher that signed the running app: the feed's SHA-256 comes from the
  same CDN as the installer, so it only catches a damaged download. An unsigned
  build therefore doesn't update itself.
- Only a copy installed by the setup updates (not the portable zip), and the
  installer must be on https, on the feed's own host.
- `BROMURE_CLIENT_UPDATE_FEED` overrides the feed URL; set but empty turns
  updates off.
- `scripts/installer-win.sh` writes the feed (`out/latest-<version>.json`,
  `FEED_BASE` = where the installers are served); `Jenkinsfile.client-windows`
  with `PUSH_RELEASE` uploads installers and feed (`tools/release-upload.mjs`,
  products `bromure-client-windows-{x64,arm64,feed}`).
