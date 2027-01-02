# Bromure Agentic Coding on Linux: release notes

## Host requirements

Besides KVM, Firecracker and the Swift runtime the install scripts copy, the
daemon links these system libraries (Ubuntu/Debian packages):

- zlib (`zlib1g`) and libbrotlidec (`libbrotli1`): the proxy decodes
  gzip, deflate and br request bodies for its content scans (zstd is
  decoded in Swift). To build: `zlib1g-dev` and `libbrotli-dev`; the build
  stops with the package to install if a header is missing.

The install scripts check the libraries and stop with the package to
install if one is missing.

PII protection also reads `/usr/share/dict/words` (`wamerican`), which every
Mac has and a minimal Ubuntu doesn't: with it, a name that is also a word
("will", "mark") is swapped only where the model saw a name. Without it,
every "will" in a conversation about a Will is swapped too. The `.deb`
depends on it; the install scripts say so if it's missing, and go on.

The install scripts also fetch the PII detector's model (Rampart, ~14 MB,
CC BY 4.0) with `scripts/fetch-pii-model.sh`: a pinned revision, every file
checked against its SHA-256. It needs `curl` and `shasum` and network access
to huggingface.co (or the files already in `$BROMURE_PII_CACHE`). A fetch
that fails stops the install. The user service puts it in
`~/.local/share/BromureAC/Models/pii-rampart`; the multi-user server beside
its binary, in `/usr/local/lib/bromure-ac/bin/pii-rampart`. Without the
model, PII protection still runs its pattern rules (emails, cards, phone
numbers…) and says so in the daemon's log, as macOS does.

## Upgrading

### The messaging connector can be set up on a server

Chatting with the Switchboard from Signal, WhatsApp or Slack needed a
connector, which only the Mac app's window could make. `bromure-ac connector
create` makes it on a Linux server, and `connector signal`, `connector
whatsapp <number>` and `connector slack` connect each service: Signal by a QR
code in the terminal or a number of its own, WhatsApp by a pairing code, Slack
by an app you create. `connector` alone shows what's connected; `stop`,
`start`, `autostart`, `test`, `disconnect` and `rm` do the rest. Beta, as on
the Mac.

### Two LAN pool changes in a row both apply

On a multi-user server, a change to the LAN address pools written within a few
milliseconds of the one before could go unnoticed by the running servers until
the next change, so an address just granted to another account wasn't refused.

### A workspace's storage names the base image

In a workspace's settings on a Linux server, Storage said "Cloned from base."
and nothing about the base image itself. It now gives the image's version and
the date it was built, as for a workspace on a Mac.

### A session its provider stopped says so

An agent stopped by a usage limit, a refused sign-in or an unreachable
provider stayed "Working" or "Ready" in the clients' session lists. Its
session now says why ("Usage limit reached", "Provider unreachable") and is
listed under "Needs you" until the agent answers again. The server reads it
from the agent's tab and its transcript, for every running session; no client
needs to have it open.

### GitHub and Linear triggers run

An automation triggered by an issue, a pull request or a commit (a watched
repository's reviews included) was always blocked on a Linux server with
"PromptGuard model not installed", even with the model there. The item's text
is now screened by PromptGuard, as on macOS, and the run goes ahead when it's
clean. The daemon downloads the model (about 285 MB) when an enabled
automation needs it, unless `BROMURE_MODELS_FETCH=0`. It also needs
onnxruntime (`libonnxruntime1.23`, or `BROMURE_ONNXRUNTIME=<path>`): without
it these runs stay blocked, and the run says so. Runs blocked before can be
started with "Run anyway".

With the model and onnxruntime there, PromptGuard also reads the findings of
repository scans and the messages between agents, which had the pattern rules
only.

### An agent on a local model stays "working" while it generates

Agents without status hooks showed as done 4 seconds into a long answer from
an external engine (vLLM, Ollama). They now show as working until it ends.

### An organization's requirements hold on an enrolled server

On a server enrolled in a bromure.io organization, the managed policy's
strict credential mode, strict sandbox and minimum kernel sentry were
ignored: each workspace ran with its own settings. They're now in force, as
on macOS. Strict credentials apply to running workspaces too; the strict
sandbox and the sentry apply at a workspace's next start. A server without a verified sentry
module catalog refuses to start a workspace the organization requires the
sentry for, as it does one that asks for it itself.

The agent's reasoning (`agent.reasoning`) was uploaded with the other events
of an enrolled server. It now stays on the server unless the organization
turns its capture on. The Security Timeline still shows it.

### Consent questions wait for a client

A credential, guardrail, supply-chain or prompt-injection question asked
while no client or terminal is attached is no longer refused at once: the
request is held, and any client that attaches before the deadline (2
minutes) can answer it. Without an answer it's refused, as before. So on a
server nobody watches, such a request now takes 2 minutes to fail; as on
macOS, `consent.timeoutSeconds` in the daemon's defaults shortens that (10
at least).

### An upstream with a dead address connects at once

A guest's connection goes to all of its destination's addresses at the same
time and uses the first that answers, as on macOS. Before, they were tried in
turn, 15 seconds each, so a host with a dead IPv6 route waited; an endpoint
passed through without TLS termination tried only the first address and
failed. When none answers, the error the guest reads names each address and
why, after 10 seconds.

### Installing the image again no longer downloads it again

`bromure-ac image install` (and `bromure-image-install`) keeps the published
image with the recommended packages, without your customize script, as
`stock.img` beside `base.img`. While the catalog still names that image, the
next install starts from it: no download and no agent installs, only packages
published since and the customize script, so revising a script takes one
short boot. The agents then stay at the versions they were installed with:
`image install --fresh` downloads and reinstalls everything.

Without a customize script `stock.img` is a hard link of `base.img` and takes
no space. With one it's a second image, sharing its blocks on btrfs or XFS;
elsewhere it takes the image's size again (several GB), and it isn't kept
when there's no room for it.

### Strict sandboxes and OpenShell policies: no proxy variables

A workspace with the strict sandbox or an OpenShell policy no longer gets
`HTTP_PROXY`, `HTTPS_PROXY` and `NO_PROXY`, as on macOS: its web traffic is
intercepted at the network instead, where the program behind each connection
is known. Through the proxy it wasn't, so in a strict sandbox a policy rule
limited to some `binaries` refused every program that honours the variables
(curl, git, npm, the agents). It applies at the next start; when a running
workspace is given a policy, a shell that is already open keeps its
variables. Other workspaces keep them, and so do all of them when the daemon
runs with `BROMURE_NO_TRANSPARENT`, and a workspace that turned the
interception off (unless it has the strict sandbox or strict credentials).

### Prompt injection: sentences in every script

The detector's closer look goes sentence by sentence. Only `.`, `!` and `?`
followed by a space ended one, so a long line of Chinese or Japanese counted
as a single sentence, cut at 720 characters: an instruction planted further
along never got that look. Every script's own full stops, question and
exclamation marks now count, with or without a space after them, as on macOS.

### Suspending needs room for the workspace's memory

A suspend writes all of the guest's memory to disk, and one that ran out of
room partway ended the VM. It's now refused unless the memory fits (and that
of other workspaces being suspended at the same time), with the VM left
running and the reason in the reply; before, 1 GB free was enough to try. When
the daemon stops, a workspace or cluster machine that can't be suspended is
shut down cleanly instead, with its usual time to power off.

### A stopped workspace's proposals and notes go with it

As on macOS, a stop or a suspend clears the policy advisor's pending
proposals, the notes telling agents what was blocked, the sandbox status, and
the stand-in keys for subscription sign-ins. They used to stay until the
daemon restarted, so a workspace started again could show the last session's
proposals, or not tell an agent about a block it had told the last one about.

### Coding tasks: attached files, hand-ins, Cancel

A task takes files (20 at most), kept in `task-attachments` beside the
board's `tasks.json` and copied into the workspace when the task runs. A
client offers it when the server's `/state` says `taskAttachments`.

A task moves to Review when its agent hands it in, no longer whenever the
agent's turn ends (a model provider's error ends one too). Tasks already
running at the upgrade keep the old rule.

A task given to a session or a room can be cancelled from its card: the
assignee is told to stop, and the card returns to the Backlog.
A Cancel confirmed for one assignee is refused if the task was handed to
someone else meanwhile (clients that don't say which run they mean still
cancel whatever is running).

While a task's start is being checked, it can't be assigned to a session or
a room, and a save keeps its workspace, assignee and repository. A task
queued for a session but started directly leaves that session's queue.

Files whose upload was cut off are deleted at the daemon's start, and after
30 minutes without a piece; they no longer pile up in `task-attachments`.

`/tasks/<id>/...` commands now need POST; another method is answered 405.

### Read-only shared folders

A workspace's shared folder can be marked read-only (`readOnlyFolderPaths` in
its document, the settings of a client that offers it). virtiofsd then serves
it with `--readonly`: nothing in the guest, root included, can write it.
Turning it on or off needs a cold boot, like adding a folder, and is refused
while the workspace is suspended. `Repo` and `repo` are two folders, each with
its own setting; an entry whose folder can't be found still marks one spelled
like it.

A suspended VM resumes only with the folders and settings it was saved with.
If the daemon can't tell whether they still match (a state saved by a
pre-release build, beside a read-only folder; a folder record it can't read),
it keeps the state and refuses the start. If the folders are the same,
`bromure-ac vm start NAME --use-saved-state` (or `vm resume`, same option)
resumes it; `bromure-ac vm start NAME --discard-saved-state` boots fresh
without it.

### Automation runs the provider stopped

A run whose agent's last turn ended in an error from its provider (a refusal,
a usage limit, a failed sign-in) stayed In Progress for good. The daemon now
reads a run's transcript once it has been quiet, every 5 minutes at most, and
such a run goes to Needs attention with the agent's own message.

### Messages that couldn't be typed

A message the daemon couldn't type into an agent's tab, or that took over 10
seconds, leaves a `send` line in its log (`journalctl`): which step
failed, how long each took, and the guest's error. Never the message or the
screen.

### `vm run` and a question holding the start

`vm run` of a workspace whose start is held by a question (a newer base
image, or a disk marked compromised) used to wait silently until someone
answered it in a client. It now answers at once, with a 409 saying the
workspace is waiting for an answer; the start goes on and boots once the
question is answered, as on macOS.

### A compromised workspace cleared or wiped from another client

"Wipe and Launch" asks before a workspace marked compromised starts. When its
mark is cleared as a false alarm meanwhile (another client,
`POST /profiles/<id>/compromised`), the question now goes away and the start
says so. When it's wiped meanwhile, "Wipe and Launch" goes on to boot it; it
was refused as if the mark had been cleared.

### A home that grows drops its older checkpoints

Once a home has grown to a bigger size, its checkpoints from before are
deleted, as on macOS: going back to one would undo the resize. This happens at
the cold boot that grows it, so until then they can still be restored
(`vm revert <VM> <CHECKPOINT> --home`, with the workspace stopped). The system
disk's checkpoints stay.

### Transcripts over a slow link

`GET /agent-sessions/<id>/transcript-tail` answers the last page (128 KB, whole
lines) and the whole transcript's `size`; a client shows it while the full one
downloads.

### Token counts in a fat client

`/state` now carries each session's token use (`tokens`), read from the
server's copy of its transcript every 30 seconds, so a fat client's session
header shows it as it does for a Mac host.

### Sessions named from their conversation

A session still called "Claude in myapp" now takes the agent's own title for
the conversation (Claude's), or the user's first request, read from the
server's copy of its transcript every 30 seconds, as on macOS. A name you gave
a session, or one its agent showed, is never replaced.

### A guest can't flood the server through its outbox

The server looks at a bounded number of the files a workspace leaves for it
(status reports, pages to open, errors) at a time, as on macOS. A workspace
that piles up thousands no longer slows the server down, and can't hide a real
sign-in page or status behind them.

### A folder's listing no longer crashes the server

Reading the last names in a folder's listing could read past the end of its
buffer and take the daemon down, most likely with thousands of files in a
workspace's outbox, which its guest can put there. Names are now read only as
far as they go.

### Workspaces a power cut took down are offered back

Workspaces that were running when the server went down without stopping them
(a power cut, a kernel panic) are offered again to the next client that
connects: "Restore Workspaces" starts them one after the other, without an
image update, and resumes the sessions that were open. The offer lapses
after 14 days. A daemon that was asked to stop (systemctl stop, kill, Ctrl-C,
its terminal closing) never leads to it, even when the stop was cut short.
A daemon run by hand now also stops its workspaces when its terminal closes;
start it with nohup to keep it running.

### PII protection

A workspace with PII protection on now has personal data in its model
requests swapped for stand-ins before they leave the machine, and the real
values put back in the replies, as on macOS (a model's WebSocket turns
too).
Rerun the install script to fetch the detector's model (see Host
requirements).

### New host libraries: zlib and libbrotlidec (prompt injection's decoding)

The daemon now links zlib and libbrotlidec (see Host requirements): install
`zlib1g` and `libbrotli1` before upgrading. With the prompt-injection policy
on, a content-coded request body to an AI host is decoded, scanned and
forwarded decoded, as on macOS; one that can't be decoded is refused (415).

### VMs without a workspace profile aren't taken back (egress firewall, linux-port cd55e0e4)

A daemon that restarts (a crash, an upgrade, `systemctl` restarting the
unit after its main process is killed) takes back the VMs still running.
Since the egress firewall, it takes back only VMs whose workspace profile
it can read, because a VM's network is governed from that profile. A VM it
can't govern is stopped (its Firecracker killed) and logged:

    'NAME': not re-adopted (invalid VM config: its workspace profile can't be read, so its network can't be governed); killed its Firecracker (pid N)

VMs started before Linux workspaces had profiles have none, so they stop
on the first daemon restart after the upgrade. Their disks are kept: a
fresh start (`bromure-ac vm start NAME`) makes their profile from the
preferences template and boots them governed.

Before upgrading a server, list each account's running VMs (`GET /vms` on
its socket). An upgrade that restarts the daemons with SIGKILL keeps every
VM that has a profile running across the restart.
