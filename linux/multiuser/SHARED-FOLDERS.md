# Shared folders on a multi-user server

What a workspace may share from the server, and how an admin lets accounts
share more.

## What every account gets

A new shared folder is refused at save unless it is in the account's home
folder (its passwd home). On a multi-user server, that usually means none:

- An account made by `bromure-ac admin add <name>` has its home in
  `/var/lib/bromure-ac/<name>`. That is Bromure's own data, which no
  workspace may see.
- An account added with `--existing` has its home under `/home`. The
  daemon can't open it: `bromure-ac@.service` runs with `ProtectHome=yes`.

Bromure's own folders are never shared, whatever the path or link that
leads to them, nor is any folder that contains one of them. On a
multi-user server these are:

- `/var/lib/bromure-ac` (every account's state, and root's vault), and
  `/opt/bromure/state` when the storage is on btrfs;
- the guest image (`/var/lib/bromure-ac-image`);
- each account's runtime folder in `/run/bromure-ac`.

A workspace keeps the folders it already shares, and they still start.

## Letting accounts share from more folders

List them in `/etc/bromure-ac/share-roots`, one full path per line. A line
starting with `#` is a comment. For example:

```
# Projects every Bromure account may share
/srv/projects
/data/datasets
```

A folder inside a listed one can then be shared by every account on this
server. The daemon runs as the account, so the usual file permissions
still decide what it can read. Changes apply to the next save: no restart
needed.

```sh
sudo install -m 644 -o root -g root /dev/stdin /etc/bromure-ac/share-roots <<'EOF'
/srv/projects
EOF
```

The daemon ignores the whole file, and logs why in the account's journal
(`journalctl -u bromure-ac@<name>`), when any of these is true:

- the file isn't owned by root, or is writable by its group or by others;
- the file is a link, or isn't a plain file;
- a folder above it (`/etc/bromure-ac`, `/etc`, `/`) isn't owned by root, is
  writable by its group or others, or is a link.

The daemon ignores a single line, and logs why, when the line:

- isn't a full path;
- is `/`;
- names a folder the daemon can't look at (anything under `/home` or
  `/root`: `ProtectHome=yes`);
- names one of Bromure's own folders, a folder inside one, or a folder
  that contains one (`/var/lib`, `/opt/bromure`, …).

A listed folder that is a link counts as the folder it leads to. A share
counts as inside a listed folder only if it is there once every link is
followed.

The listed folders are also where the server folder picker starts
(`GET /host-folders`) for an account whose home can't be listed. Typing a
path inside one of them works for every account.

## Read-only unless you allow writes

`bromure-ac@.service` runs with `ProtectSystem=strict`: apart from the
account's own state and runtime folders, the whole system is read-only for
the daemon and the processes that serve its shares. So a workspace can read
a folder from `/srv/projects`, but its writes fail with "Read-only file
system". When a save shares such a folder, the daemon's answer says so:
"“/srv/projects/app” is read-only on this server: the workspace can read it
but not write to it."

To let workspaces write there, add the folder to the unit for every
account:

```sh
sudo systemctl edit bromure-ac@.service
```

```ini
[Service]
ReadWritePaths=/srv/projects
```

Then restart each account's daemon (`sudo systemctl restart
bromure-ac@<name>.service`). Its VMs are suspended on stop and taken back at
start. Writes then follow the folder's own permissions for that account.
