# Bromure Agentic Coding — Profile Settings Reference

Each profile in Bromure Agentic Coding has its own independent configuration across eleven panels, accessed by clicking the gear icon next to a profile in the picker.

---

## General

<p align="center">
  <img src="../Resources/ac/editor_general_en.jpg" width="600" alt="General settings panel">
</p>

Basic identity and behavior for the profile.

| Setting | Description |
|---|---|
| **Name** | The display name shown in the profile list. |
| **Color** | A colored dot drawn next to the profile in the picker to visually distinguish profiles. Options: Blue, Red, Green, Orange, Purple, Pink, Teal, Gray. |
| **Keyboard layout** | The keyboard layout used inside the VM. "Auto (match macOS)" dynamically mirrors whichever input source is active on the host, with live updates when you switch. Select any other layout to pin the VM to a specific XKB layout regardless of macOS state. |
| **Key repeat delay** | Time in milliseconds before a held key starts repeating inside the VM. Defaults to your macOS value; change it to override the X11 key-repeat cadence independently of the host. |
| **Key repeat rate** | Repeat frequency in Hz once the delay has elapsed. Defaults to your macOS value. Useful when the X-server pipeline makes typing feel laggier than in a Cocoa app — bumping the rate 2× the macOS value is a common fix. |
| **When closing the window** | What happens to the VM when you close a session window: **Suspend** (saves RAM to disk for instant resume — default), **Shut down** (clean ACPI poweroff), or **Ask** (prompt each time). |
| **Start this VM at login** | When enabled, installs a per-user macOS LaunchAgent (`io.bromure.agentic-coding.boot`) that starts `bromure-ac` headless at login and boots this profile automatically — no admin password required. The LaunchAgent is removed automatically if no profiles have this on. Takes effect at the next macOS login. Off by default. |
| **Notes (optional)** | A short note about the profile. Shown as a tooltip when you hover over the profile in the list. |

---

## Agents

<p align="center">
  <img src="../Resources/ac/editor_agent_en.jpg" width="600" alt="Agents settings panel">
</p>

Choose which coding agents are available in this profile and how they authenticate. The agent marked **Primary** is auto-launched in the first kitty tab when a session opens; other enabled agents are installed and authenticated but started on demand from a new tab.

| Setting | Description |
|---|---|
| **Claude Code** | Enable or disable the Claude Code agent for this profile. Toggle on to configure. |
| **Claude Code — Primary** | Mark Claude Code as the primary agent (auto-launched on session start). Click "Primary" on any enabled agent to promote it. |
| **Claude Code — Auth** | Authentication method for Claude Code: **API token** (paste an `ANTHROPIC_API_KEY` — injected as an env var, never written into the VM directly), **Subscription (interactive login)** (run `claude login` once inside the VM), **Bedrock (AWS)** (use your AWS credentials via the Bedrock runtime — requires AWS credentials configured in the Credentials tab), or **Local model** (route Claude Code's inference calls to an on-device MLX model running on the host; the active model is selected in the **Local Models** panel — greyed out until at least one model is installed there). |
| **Claude Code — Require approval to use** | (Token mode only.) When enabled, every fake→real swap of the Anthropic API key shows a host-side consent dialog before the key is forwarded. Off by default. |
| **Claude Code — Default Model ID** | (Bedrock mode only.) Override the Bedrock model ID Claude Code uses, e.g. `us.anthropic.claude-sonnet-4-6-v1:0`. Leave empty to use Claude Code's built-in default. |
| **Codex** | Enable or disable the OpenAI Codex agent for this profile. Toggle on to configure authentication. |
| **Codex — Auth** | Authentication method for Codex: **API token** (paste an `OPENAI_API_KEY`) or **Subscription (interactive login)** (run `codex login` once inside the VM). |
| **Codex — Require approval to use** | (Token mode only.) When enabled, every fake→real swap of the OpenAI API key shows a host-side consent dialog before the key is forwarded. Off by default. |
| **Grok Build** | Enable or disable the Grok Build (xAI) agent for this profile. Toggle on to configure. |
| **Grok Build — Auth** | Authentication method for Grok Build: **API token** (paste an `XAI_API_KEY` — injected as an env var; the proxy swaps the fake `xai-brm-…` key back to the real value on requests to `api.x.ai`, so the real key never enters the VM) or **Subscription (interactive login)** (run `grok login` once inside the VM). Bedrock is not available for Grok Build. |
| **Grok Build — Require approval to use** | (Token mode only.) When enabled, every fake→real swap of the xAI API key shows a host-side consent dialog before the key is forwarded. Off by default. |

---

## Fusion

<p align="center">
  <img src="../Resources/ac/editor_fusion_en.jpg" width="600" alt="Fusion settings panel">
</p>

**Fusion (BETA)** answers each prompt with *multiple* models at once: a judge model maps where the drafts agree, conflict, and each shine, then synthesizes a single best reply that is delivered to Claude Code as if one model wrote it. Fusion runs on the **Claude Code** session (it works by intercepting Claude's API), so it needs at least two configured agents in this profile. It is engaged per session from the ⚡ button in the session window's title bar; the configuration below sets which agents take part and which model judges.

| Setting | Description |
|---|---|
| **Models to fuse** | The models whose drafts are fused. Your Claude Code session is always one of the fused models; pick the others. Each cloud agent with a usable credential (configured in the Agents pane) gets a checkbox; agents without a credential are shown disabled with a "— no cloud credential" hint. A **Local model** checkbox is also available to fuse in the on-device MLX model as an additional leg (requires a model downloaded in the **Local Models** panel). At least two models must be enabled for Fusion to be usable. |
| **Judge — Provider** | Which configured agent's model acts as the judge that weighs the drafts and writes the final answer. Defaults to the first usable agent. |
| **Judge — Model** | The specific model used for judging, fetched live for the chosen provider. Leave on **(default)** to let the provider pick, or select a specific model; a previously-saved custom model stays selectable even if it is not in the fetched list. |

---

## Folders

<p align="center">
  <img src="../Resources/ac/editor_folders_en.jpg" width="600" alt="Folders settings panel">
</p>

Mac folders to share into the VM. Each folder is mounted at `/home/ubuntu/<basename>` (e.g., `~/Documents` → `~ubuntu/Documents`). Capped at 8 folders per profile.

| Setting | Description |
|---|---|
| **Folder list** | The host paths currently shared into the VM. Each row shows the folder name and its full path on your Mac. Click the minus button to remove a share. |
| **Add folder…** | Opens a file picker to select one or more directories to share. Greyed out when 8 folders are already configured. |

---

## Credentials

<p align="center">
  <img src="../Resources/ac/editor_credentials_en.jpg" width="600" alt="Credentials settings panel">
</p>

Secrets and identities injected into the VM at session start. All real values stay on the host; the MITM proxy substitutes them for fake placeholders on the wire so secrets never enter the VM's address space.

| Setting | Description |
|---|---|
| **Git Identity — Name** | Written to `user.name` in `~/.gitconfig` inside the VM. Leave blank to keep git's defaults. |
| **Git Identity — Email** | Written to `user.email` in `~/.gitconfig` inside the VM. Leave blank to keep git's defaults. |
| **SSH Keys** | Expandable section. Manages the auto-generated ed25519 keypair (one per profile) and any imported private keys. The generated public key is shown here for pasting into github.com/settings/keys. Imported keys (RSA, ed25519, ecdsa, including passphrase-protected ones) are loaded into the per-profile bromure ssh-agent at every session launch; passphrases are stored in the macOS Keychain. |
| **SSH Keys — Require approval to use** | When enabled, every SSH sign request using this key shows a host-side consent dialog. The user picks a time-bounded grant (5 min / 1 hr / rest of session) or denies. Off by default. |
| **GitHub Tokens** | Expandable section. Personal access tokens for git over HTTPS to github.com. Written to `~/.git-credentials` and picked up by the `gh` CLI automatically. The real token stays on the host; the proxy swaps a fake on outbound requests. |
| **GitHub Tokens — Require approval to use** | (Per-token.) When enabled for a given token entry, every fake→real swap of that token shows a host-side consent dialog. Off by default. |
| **GitLab Tokens** | Expandable section. Personal access tokens for git over HTTPS to gitlab.com and self-hosted GitLab instances. Picked up by the `glab` CLI automatically. |
| **GitLab Tokens — Require approval to use** | (Per-token.) When enabled for a given token entry, every fake→real swap of that token shows a host-side consent dialog. Off by default. |
| **Bitbucket Tokens** | Expandable section. App passwords for git over HTTPS to bitbucket.org. |
| **Bitbucket Tokens — Require approval to use** | (Per-token.) When enabled for a given token entry, every fake→real swap of that token shows a host-side consent dialog. Off by default. |
| **Linear** | Expandable section. Personal API key (`lin_api_…`) from linear.app → Settings → API. Injected as `LINEAR_API_KEY` env in the VM — the Linear SDK, MCP servers and CLI tools pick it up automatically. The real key stays on the host; the proxy swaps a fake on outbound requests to `linear.app` (including `api.linear.app` and `mcp.linear.app`). |
| **Linear — Require approval to use** | When enabled, every fake→real swap of the Linear API key shows a host-side consent dialog. Off by default. |
| **Kubernetes** | Expandable section. One entry per cluster context. Bromure generates a synthetic `~/.kube/config` in the VM with throwaway client certs; real credentials stay on the host and are substituted by the proxy on API-server requests. Exec-plugin contexts are polled on the host so `kubectl` always sees a fresh token. Contexts can be added manually or imported from an existing kubeconfig file. |
| **Kubernetes — Require approval to use** | (Per-context.) When enabled for a given kubeconfig context, every fake→real swap of its bearer token or exec-plugin output shows a host-side consent dialog. Off by default. |
| **DigitalOcean** | Expandable section. Personal access token from cloud.digitalocean.com. Injected as `DIGITALOCEAN_ACCESS_TOKEN` env and `~/.config/doctl/config.yaml` — `doctl auth init` is unnecessary. |
| **DigitalOcean — Require approval to use** | When enabled, every fake→real swap of the DigitalOcean personal access token shows a host-side consent dialog. Off by default. |
| **AWS** | Expandable section. AWS credentials for the `aws` CLI and SDKs. Supports **Static keys** (Access Key ID + Secret Access Key + optional Session Token + default region) and **SSO / Identity Center** (select a named profile from `~/.aws/config`). The real secret never reaches the VM — the host's MITM proxy intercepts and re-signs SigV4 requests with the real material; if the proxy is bypassed, AWS rejects with `InvalidSignatureException`. |
| **AWS — Require approval to use** | When enabled, every host-side SigV4 signing call (one per AWS API request) shows a consent prompt until a time-bounded grant covers it. |
| **Container Registries** | Expandable section. Per-registry HTTP Basic auth for `docker pull` / `docker push`. Supports Docker Hub, GHCR, GitLab Container Registry, Quay, and arbitrary private registries. A fake `base64("<user>:<derived>")` is written to `~/.docker/config.json` in the VM; the proxy substitutes the real value on the wire. Can be populated by importing an existing `~/.docker/config.json`. |
| **Container Registries — Require approval to use** | (Per-registry.) When enabled for a given registry entry, every fake→real swap of its Basic-auth credentials shows a host-side consent dialog. Off by default. |
| **Other API keys** | Expandable section. Manual token-swap rules for any API beyond the auto-handled ones (Anthropic, OpenAI, GitHub, GitLab, DigitalOcean, Kubernetes). Each entry mints a fresh fake (`brm_…`) exported as a named env var inside the VM; the proxy swaps it back to the real value on outbound requests to the optionally-specified host. |
| **Other API keys — Require approval to use** | (Per-token.) When enabled for a given manual token entry, every fake→real substitution for that token shows a host-side consent dialog. Off by default. |
| **MongoDB** | Expandable section. MongoDB Atlas Data API endpoints. Each entry specifies a display name, the bare hostname of the endpoint, authentication kind (**API key**, **Bearer token**, or **Username + password**), and one or more env var names under which the fake credential is exported into the VM. The real secret stays on the host; the proxy swaps it on outbound requests to the specified host. A per-endpoint Guardrails mode (Off / Prompt before write / Block destructive / Read-only) can also be set here and is enforced in the proxy — `deleteOne`/`deleteMany` = destructive, `find`/`aggregate` = read. |
| **MongoDB — Require approval to use** | (Per-endpoint.) When enabled for a given endpoint, every fake→real swap of its credential shows a host-side consent dialog. Off by default. |
| **ClickHouse** | Expandable section. ClickHouse HTTP interface endpoints. Each entry specifies a host, authentication kind, env var names, and an optional Guardrails mode. The proxy intercepts requests to the host and substitutes the real credential on the wire. Guardrails classify SQL by leading keyword: `DROP`/`TRUNCATE`/`DELETE` = destructive; `INSERT`/`CREATE` = write; `SELECT`/`SHOW` = read. |
| **ClickHouse — Require approval to use** | (Per-endpoint.) When enabled for a given endpoint, every fake→real swap of its credential shows a host-side consent dialog. Off by default. |
| **Elasticsearch** | Expandable section. Elasticsearch endpoints. Each entry specifies a host, authentication kind, env var names, and an optional Guardrails mode. Guardrails classify by HTTP method and path: `DELETE` and `_delete_by_query` = destructive; `_search`/`_count`/`_msearch` = read; `_bulk`/index/`_update` = write. |
| **Elasticsearch — Require approval to use** | (Per-endpoint.) When enabled for a given endpoint, every fake→real swap of its credential shows a host-side consent dialog. Off by default. |

---

## Environment

<p align="center">
  <img src="../Resources/ac/editor_environment_en.jpg" width="600" alt="Environment settings panel">
</p>

Plain `KEY=VALUE` pairs exported into every shell in the VM via `proxy.env` (sourced from `.bashrc`). Values are written verbatim — no proxy substitution — so do not put secrets here. Intended for non-secret toggles such as log levels, feature flags, and build options.

| Setting | Description |
|---|---|
| **Variable list** | The environment variables currently configured. Each row has a name field and a value field. Click the minus button to remove a variable. |
| **Add variable** | Appends a new empty `KEY=VALUE` row. |

---

## MCP

<p align="center">
  <img src="../Resources/ac/editor_mcp_en.jpg" width="600" alt="MCP settings panel">
</p>

Model Context Protocol servers that give the agent access to external tools and context. Configurations are translated into the appropriate format for the active agent (Claude Code JSON or Codex TOML) and injected into the VM at boot.

| Setting | Description |
|---|---|
| **Server list** | MCP servers currently configured for this profile. Each server can be toggled on or off independently. Supports **HTTP** transport (a URL-based remote server, with optional bearer token) and **stdio** transport (a local command launched inside the VM). |
| **Add server** | Appends a new MCP server entry. |

---

## Tracing

<p align="center">
  <img src="../Resources/ac/editor_tracing_en.jpg" width="600" alt="Tracing settings panel">
</p>

Controls how the MITM proxy records traffic for this profile. Higher levels write encrypted body files to disk; all are opt-in. Recorded data can be viewed in App → Trace Inspector (⇧⌘I).

| Setting | Description |
|---|---|
| **Session trace** | How aggressively the proxy records traffic. **Off** — nothing recorded. **Activity** — metadata only: host, status, latency, swap report, leak warnings; no request or response bodies. **AI request details** — same as Activity, plus full bodies for known LLM hosts (Anthropic, OpenAI, Google, Cohere, Mistral, Perplexity, x.ai, Groq, Replicate, HuggingFace). Default for new profiles. **Everything** — bodies for every host; uses disk space fastest (capped at 100 MB per session / 5 GB total). Bodies are AES-GCM encrypted with the same keychain key as profile secrets. |
| **Private mode** | (Only shown on Macs enrolled with a bromure.io workspace.) When enabled, sessions for this profile do not stream metadata (tools, files, commands, token usage) to the workspace. The local trace inspector is unaffected. Useful when working with a personal API key you do not want your admin to see. |
| **Claude subscription token swap** | (Shown only after the proxy has prompted about this profile.) Displays whether the real Claude OAuth tokens are currently being swapped by the proxy (**Active**) or whether the user declined the swap (**Declined**). A reset button lets the user be asked again on the next session. |
| **Codex subscription token swap** | Same three-state swap consent as above, scoped to the Codex / ChatGPT OAuth tokens (`~/.codex/auth.json`). Shown independently so a profile that uses both agents can manage each provider separately. |

---

## Guardrails

<p align="center">
  <img src="../Resources/ac/editor_guardrails_en.jpg" width="600" alt="Guardrails settings panel">
</p>

Host-side policy engine that strips destructive operations from the protocols the agent speaks. Enforcement happens inside the MITM proxy on the host, so a misbehaving or compromised agent in the VM cannot bypass it — blocked calls return a hard 403 error that the agent sees as a normal API failure.

Each resource supports three modes: **Off** (no filtering — default), **Block destructive** (block deletes/drops/terminates; allow creates and updates), or **Read-only** (block every mutation; reads only).

| Setting | Description |
|---|---|
| **Kubernetes** | Guardrail mode for the Kubernetes API servers configured in this profile's kubeconfigs. HTTP method-based: `DELETE` = destructive (includes `deletecollection`); all writes are blocked in read-only mode. A warning is shown if no kubeconfigs are configured. |
| **AWS** | Guardrail mode for all `*.amazonaws.com` APIs. Classified by action name extracted from the `X-Amz-Target` header (JSON-protocol services like DynamoDB/Lambda) or the `Action=` form parameter (query-protocol services like EC2/IAM/SQS); falls back to HTTP method for S3 and REST-style requests. `Delete*`/`Terminate*`/`Remove*`/`Purge*`/`Destroy*` = destructive; `Get*`/`List*`/`Describe*` = read. |
| **DigitalOcean** | Guardrail mode for `api.digitalocean.com` and `*.digitalocean.com`. HTTP method-based: `DELETE` = destructive; `GET`/`HEAD` = read. |
| **Docker registries** | Guardrail mode for the container registries configured in this profile's Credentials. HTTP method-based against the registry's hostname: `DELETE` = destructive (tag/manifest deletion); `GET`/`HEAD` = read (pull); `PUT`/`POST` = write (push). A warning is shown if no registries are configured. |
| **GitHub** | Guardrail mode for `github.com` REST API and git over HTTPS. Method-based for REST; git push (`git-receive-pack`) is treated as a write and blocked in read-only mode; git fetch (`git-upload-pack`) is always allowed. |
| **GitLab** | Guardrail mode for `gitlab.com` REST API and git over HTTPS. Same classification logic as GitHub. |
| **Bitbucket** | Guardrail mode for `bitbucket.org` REST API and git over HTTPS. Same classification logic as GitHub. |
| **Databases** | Per-endpoint Guardrails mode for each HTTPS database endpoint configured under Credentials (MongoDB, ClickHouse, Elasticsearch). Shown here as individual rows, one per endpoint. Modes and classification rules match those described in the Credentials section for each engine. A prompt is shown if the endpoint's host is not yet set. |

---

## Supply Chain

<p align="center">
  <img src="../Resources/ac/editor_supplychain_en.jpg" width="600" alt="Supply Chain settings panel">
</p>

Bromure scans every package fetch (npm, PyPI, Cargo, RubyGems, Maven, NuGet, Go modules, Packagist) through the host MITM proxy and applies these policies before the agent sees the response. The in-VM `.npmrc` / `pip.conf` can only further restrict these settings — they cannot loosen them. Use the per-package allowlists for surgical overrides. All severity pickers offer **Low and above**, **Medium and above**, **High and above**, or **Critical only**.

| Setting | Description |
|---|---|
| **Age gate — Refuse packages younger than the cutoff** | When enabled, blocks packages newer than the minimum-age cutoff, defending against freshly-published malicious releases. On by default (2-day minimum age). |
| **Age gate — Minimum age** | The cutoff in days (0–90). Floating refs (`latest`, semver ranges) silently resolve to the newest version older than the cutoff; pinned references to too-fresh versions get a 451 with a clear Bromure error. |
| **Age gate — Exempt packages** | Per-package allowlist exempted from the age gate. Format: `npm:axios` (ecosystem-qualified) or just `axios` (any ecosystem). |
| **OSV vulnerability check** | When enabled, looks up packages on api.osv.dev (free, no key required) and blocks those at or above the chosen severity. Aggregates the GitHub Advisory Database, PyPI advisories, Go's database, RubySec, etc. Off by default — a low-severity CVE in a transitive subpackage shouldn't interrupt a workflow. |
| **OSV — Block at severity** | The severity threshold at or above which a package with a known vulnerability is blocked. |
| **Package filtering** | Selects the package-filtering provider: **None**, **socket.dev**, or **Depi**. One provider at a time — socket.dev vets each package against its reputation database before Bromure lets the fetch through, while Depi replaces the npm registry outright (every npm fetch is re-routed to its filtering registry). Stored keys are kept when switching. |
| **socket.dev — API key** | A socket.dev API token (from socket.dev/dashboard/settings/api-tokens) that unlocks the two socket.dev checks below. Stored host-side only — never exported into the VM; calls go directly to api.socket.dev from the host's MITM proxy. The toggles below are disabled until a key is entered. |
| **socket.dev — Block compromised packages** | When enabled, blocks packages socket.dev flags as compromised: rogue install scripts, malware, typosquats, or suspicious telemetry. |
| **socket.dev — Block packages with known CVEs** | When enabled, blocks packages with known CVEs at or above the CVE block threshold. |
| **socket.dev — CVE block threshold** | The severity threshold for the socket.dev CVE block. Disabled unless "Block packages with known CVEs" is on. |
| **Depi — API key** | A Depi API key (landh.tech). With Depi selected and a key entered, the host MITM proxy re-routes every npm registry request (metadata, tarballs, audit — everything addressed to registry.npmjs.org) to Depi's npm-compatible secure registry at depi-npm-proxy.landh.tech, authenticated with the key as a Bearer token. The key is stored host-side only and never exported into the VM. If Depi rejects the key, the npm install fails with a clear Bromure error, the rejection is recorded in the Security Log, and a one-shot alert is raised. The other supply-chain layers (age gate, OSV, script-strip) still apply on top. |
| **Install scripts — Strip install scripts** | When enabled, strips `preinstall` / `install` / `postinstall` / `prepare` from npm tarballs on the fly. Bromure rewrites the tarball, removes the script keys from `package.json`, and updates the registry metadata hash so npm's verification still passes for unpinned installs. |
| **Install scripts — Allowlist** | Packages permitted to keep their install scripts (binding compilers like better-sqlite3 or node-canvas legitimately need them). Format: `npm:better-sqlite3`. |
| **Lockfile-pinned installs — Prompt before passing through** | When enabled, prompts before passing lockfile-pinned tarballs through unmodified (`npm ci`, `pip --require-hashes`). These use cryptographic integrity hashes baked into a lockfile that Bromure can't rewrite without breaking verification, so the first lockfile-pinned fetch in a batch pops a host dialog (Allow once / 15 min / for the session / Don't allow) and the entire batch follows that decision. |

---

## Prompt Injection

<p align="center">
  <img src="../Resources/ac/editor_promptinjection_en.jpg" width="600" alt="Prompt Injection settings panel">
</p>

Bromure scans the agent's AI traffic on-device for injected / rogue instructions — nothing leaves the Mac. Each detector uses a local model, downloaded from bromure.io the first time you enable it. Detections surface in the **Security Log** window (Window → Security Log…).

| Setting | Description |
|---|---|
| **Detect prompt injection in source code** | When enabled, scores the file contents, web pages, and tool output the agent reads (its `tool_result` blocks) with the local PromptGuard model. Catches "ignore previous instructions / exfiltrate secrets" hidden in a rogue repository. Downloads ~272 MB on first enable. |
| **Detect rogue instructions in CLAUDE.md files and similar** | When enabled, scores the instruction / settings files Claude Code, Codex, and Grok load as authority (CLAUDE.md, AGENTS.md, GROK.md, and nested / global variants) using a fine-tuned ModernBERT classifier plus a deterministic scanner that catches invisible-Unicode obfuscation (zero-width / bidirectional / Unicode-tag payloads) the model can't read. Downloads ~571 MB on first enable. |
| **When an injection is detected — Log but continue** | Records each detection to the Security Log window and lets the request proceed. The default. |
| **When an injection is detected — Ask me what to do** | Pauses the outbound request and shows the flagged text in a dialog; choose to allow it through or block it. |
| **When an injection is detected — Block unilaterally** | Blocks the request outright before the model sees the content — the agent gets a hard HTTP 451 error. |

---

## Appearance

<p align="center">
  <img src="../Resources/ac/editor_appearance_en.jpg" width="600" alt="Appearance settings panel">
</p>

Visual appearance of the kitty terminal window. Defaults are seeded from your macOS Terminal.app default profile.

| Setting | Description |
|---|---|
| **Font** | The font family used in the terminal. Choose from any font installed on your Mac. Size is set in points via a stepper. Only font families without a leading `.` are offered — macOS-internal names that Linux fontconfig cannot resolve are excluded. |
| **Cursor** | Cursor shape inside the terminal: **Block**, **Beam (I-cursor)**, or **Underline**. |
| **Colors — Background** | Terminal background color, as a color picker swatch. |
| **Colors — Text** | Terminal foreground (text) color, as a color picker swatch. |
| **Opacity** | Combined window and terminal opacity, from 30% to 100%. Applied as both kitty's `background_opacity` (requires a compositor in the VM) and the macOS window's `alphaValue` (always effective — produces a see-through-to-the-desktop effect). Default is 97%. |
| **Ligatures** | When enabled, the terminal renders programming ligatures — multi-character sequences such as `<=`, `==`, and `=>` are drawn as single combined glyphs. Disabled by default (kitty's `disable_ligatures always` is active unless this is turned on). Only visible with fonts that include ligature tables, such as JetBrains Mono or Fira Code. |
| **Reset to Terminal.app** | Restores all appearance fields to the values read from your macOS Terminal.app default profile at app startup. |

---

## Resources

<p align="center">
  <img src="../Resources/ac/editor_resources_en.jpg" width="600" alt="Resources settings panel">
</p>

Storage layers, memory, and network configuration for the profile's VM.

### Storage

Three layers stack to make the profile's environment. The bottom layer is shared and immutable; the top two are per-profile and can be erased independently.

| Setting | Description |
|---|---|
| **Your home folder** | The per-profile `/home/ubuntu` directory — dotfiles, `.ssh` keys, `npm-global`, `.cargo`, shell history, and anything else the agent writes to home. Shows last-active time and current size. **Erase home…** wipes this layer and resets the home directory to its post-clone state. |
| **Workspace system disk** | A read-write copy of the base OS cloned specifically for this workspace. Holds anything installed via `sudo apt install`, edits to `/etc`, `/var`, and system-level config. **Reset to base…** discards all system-level changes and re-clones from the current base image. |
| **Base OS image** | The shared, immutable base image: Ubuntu Noble + Node, Claude Code, Codex, kitty, gh, glab, fonts. Shared by every profile; read-only at runtime. Shows the current version stamp and build date. Rebuilt via the app menu (takes ~5–10 minutes). |

### Memory

| Setting | Description |
|---|---|
| **VM RAM** | RAM allocated to this profile's VM, in GB (2–32 GB, step 2). Defaults to a host-scaled value (2 GB on hosts with less than 16 GB RAM, 4 GB under 18 GB, 6 GB up to 36 GB, 8 GB on larger machines). Increase this if Claude / Codex feels sluggish or Rust builds run out of memory. |

### Network

| Setting | Description |
|---|---|
| **Network mode** | **NAT** (default) — the VM shares your Mac's network connection via VZ's built-in NAT; egress works, nothing on your LAN can reach the VM. **Bridged** — the VM gets its own LAN-routable IP address via DHCP on the chosen physical interface. |
| **Interface** | (Bridged mode only.) The physical network interface the VM bridges to. Defaults to the first available bridged interface if left unset. |
