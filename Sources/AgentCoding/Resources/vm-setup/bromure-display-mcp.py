#!/usr/bin/env python3
"""Bromure "display" MCP server (stdio): show the user a picture, a video or a
chart in the chat — or hand them a file to download.

Nothing is sent anywhere from here. The chat renders these tool calls from the
agent's own transcript — the call's arguments are all it needs — as inline
cards the user can pop out into a window. This server only checks the
arguments so a bad call fails loudly to the agent instead of showing the user
a broken card.
"""
import datetime
import hashlib
import json
import mimetypes
import math
import os
import re
import shutil
import sys

PROTOCOL = "2025-03-26"

IMAGE_EXT = {".png", ".jpg", ".jpeg", ".gif", ".webp", ".heic", ".heif", ".bmp", ".tif", ".tiff"}
VIDEO_EXT = {".mp4", ".m4v", ".mov"}
MAX_IMAGE = 25 * 1024 * 1024
MAX_VIDEO = 500 * 1024 * 1024
MAX_SPEC = 2 * 1024 * 1024
MAX_SEND = 16 * 1024 * 1024 * 1024

INSTRUCTIONS = (
    "Show the user something visual, right in the Bromure chat: show_media for an "
    "image or a video file on this machine, show_chart for an interactive data chart "
    "(a Vega-Lite spec). The user sees it inline and can pop it out into its own "
    "window. Use it whenever a picture says it better than text: a screenshot, a "
    "rendered result, a plot of numbers you computed. send_file hands the user a file "
    "to download to their own computer (a build, a report, an archive, a dataset) — "
    "the way to give them something they asked for, since they can't reach this "
    "machine's disk. When the user asks to create or update a mod, call show_mod to publish it in Bromure's Mods menu. "
    "Claude terminal plugins and dev-mods cannot appear there."
)

def string(limit):
    return {"type": "string", "minLength": 1, "maxLength": limit}


def objects(limit, fields, required):
    return {"type": "array", "maxItems": limit, "items": {
        "type": "object", "additionalProperties": False, "properties": fields, "required": required}}


TOOLS = [
    {
        "name": "show_mod",
        "description": (
            "Create or update a Bromure mod (a pinnable native dashboard in this conversation). Publish the whole panel "
            "again with the same id to refresh. Rows are filterable metrics, optionally with a progress "
            "percentage. Include at least one of rows, charts, media, files or note. Charts use "
            "unique labels and equal-length series for line, area, bar, point, donut, heatmap and table. For parts of a whole (a pie) use donut: one series, each label a part, no negative values, best with six parts or fewer. A few rows show as key figures above the charts. For a heat map prefer kind heatmap over PNG. Each series is a column and each label a row. For sankey use links "
            "(source,target,value), positive weights, no cycles. For gantt use tasks (unique name, "
            "start and end as inclusive YYYY-MM-DD dates, optional integer progress 0–100 and "
            "dependsOn list of task names). Omit labels and series for those two kinds. Media and files "
            "use absolute paths on this machine. Use a new path for each new image or video. "
            "Use widgets for custom layouts. A box with id groups later widgets via parent; layout row or column. "
            "For a heatmap or raster use columns and labels (row names) plus flat row-major numeric values. "
            "For table use columns and lines of tab-separated cells. For code/diff, markdown, text, svg, client, shader use text "
            "(SVG document for svg/client/shader). Client templates can use {{x}}, {{y}} (0-100), {{clicks}} and animated SVG. "
            "Shader adds a pointer-following glow. Image uses inline PNG data URL in text. Link uses https href. "
            "Input/select/tabs require id, select/tabs use options. Button sets target to value. Show {{id}} in text "
            "or use when='id=value' to toggle sections. Controls are local only. "
            "Action buttons preview a prompt the user may put in their draft. Nothing runs "
            "automatically. Use plain text. Limit 64 KiB."
        ),
        "inputSchema": {
            "type": "object", "additionalProperties": False,
            "properties": {
                "id": dict(string(48), pattern="^[a-zA-Z0-9_-]+$"),
                "title": string(100),
                "note": string(2000),
                "widgets": objects(64, {
                    "kind": {"type": "string", "enum": ["box","text","markdown","link","code","diff",
                        "button","input","select","tabs","raster","heatmap","svg","image","client","shader","table"]},
                    "id": dict(string(48), pattern="^[A-Za-z0-9_-]+$"),
                    "parent": string(48), "label": string(120), "text": string(48000),
                    "layout": {"type":"string","enum":["row","column"]},
                    "color": dict(string(7), pattern="^#[0-9a-fA-F]{6}$"),
                    "style": {"type":"string","enum":["heading","muted","bold","italic","mono"]},
                    "href": dict(string(2048), pattern="^https://[^\\s]+$"),
                    "when": string(180), "target": string(48), "value": string(120),
                    "options": {"type":"array","items":string(120),"maxItems":64},
                    "columns": {"type":"array","items":string(80),"maxItems":128},
                    "labels": {"type":"array","items":string(80),"maxItems":128},
                    "values": {"type":"array","items":{"type":"number","minimum":-1e15,"maximum":1e15},"maxItems":4096},
                }, ["kind"]),
                "charts": objects(4, {
                    "title": string(100), "unit": string(24),
                    "kind": {"type": "string", "enum": ["line", "area", "bar", "point", "donut", "heatmap", "table", "sankey", "gantt"]},
                    "labels": {"type": "array", "items": string(64), "uniqueItems": True,
                               "minItems": 1, "maxItems": 128},
                    "series": dict(objects(6, {
                        "name": string(64),
                        "values": {"type": "array", "minItems": 1, "maxItems": 128,
                                   "items": {"type": "number", "minimum": -1e15, "maximum": 1e15}},
                    }, ["name", "values"]), minItems=1),
                    "links": dict(objects(64, {
                        "source": string(64), "target": string(64),
                        "value": {"type": "number", "minimum": 1e-12, "maximum": 1e15},
                    }, ["source", "target", "value"]), minItems=1),
                    "tasks": dict(objects(64, {
                        "name": string(64), "start": string(10), "end": string(10),
                        "progress": {"type": "integer", "minimum": 0, "maximum": 100},
                        "dependsOn": {"type": "array", "items": string(64), "uniqueItems": True, "maxItems": 8},
                    }, ["name", "start", "end"]), minItems=1),
                }, ["title", "kind"]),
                "media": objects(4, {
                    "path": dict(string(4096), description="Absolute path to an image or video."),
                    "title": string(100), "caption": string(500),
                }, ["path"]),
                "files": objects(4, {
                    "path": dict(string(4096), description="Absolute path to a file for download."),
                    "note": string(500),
                }, ["path"]),
                "rows": dict(objects(64, {"label": string(100), "value": string(500),
                    "percent": {"type": "integer", "minimum": 0, "maximum": 100},
                    "tone": {"type": "string", "enum": ["normal", "good", "warning", "bad"]}},
                    ["label", "value"]), minItems=0),
                "actions": objects(8, {"label": string(60), "prompt": string(2000)}, ["label", "prompt"]),
            },
            "required": ["id", "title"],
        },
    },
    {
        "name": "show_media",
        "description": (
            "Show the user an image (png, jpg, gif, webp, heic, …) or a video (mp4, mov, "
            "m4v) in the chat, inline with a button to pop it out. `path` must be an "
            "ABSOLUTE path to a file on this machine. Images up to 25 MB, videos up to "
            "500 MB (H.264/HEVC in mp4/mov plays everywhere)."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "path": {"type": "string", "description": "Absolute path of the image or video file."},
                "title": {"type": "string", "description": "A short title shown above it."},
                "caption": {"type": "string", "description": "Optional text shown under it."},
            },
            "required": ["path"],
        },
    },
    {
        "name": "show_chart",
        "description": (
            "Show the user an interactive chart in the chat (inline, with a pop-out window). "
            "`spec` is a Vega-Lite v5/v6 specification (a JSON object: mark, encoding, "
            "data.values …) with the data INLINE in data.values — no URLs or files. "
            "Interactivity is yours to add: tooltips (\"tooltip\": true in the mark or a "
            "tooltip encoding), zoom/pan (params: [{name: 'grid', select: 'interval', "
            "bind: 'scales'}]), legend filters (a point selection bound to the legend), "
            "brushing. In the chat the trackpad scrolls the conversation (the user zooms "
            "with ⌥-scroll, or pops the chart out). Leave width as \"container\" so it fits "
            "the chat and the window."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "spec": {"type": "object", "description": "The Vega-Lite specification, data inline."},
                "title": {"type": "string", "description": "A short title shown above the chart."},
                "caption": {"type": "string", "description": "Optional text shown under it."},
            },
            "required": ["spec"],
        },
    },
    {
        "name": "send_file",
        "description": (
            "Send the user a file to download: it appears in the chat as a download card, "
            "and they save it on their own computer (they can't browse this machine's disk). "
            "Use it to deliver something they asked for — a build, a report, an export, an "
            "archive. `path` must be an ABSOLUTE path to a regular file on this machine, up "
            "to 16 GB; for a folder, make an archive first (tar/zip) and send that. `note` "
            "is an optional line shown with it (what it is, how to use it)."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "path": {"type": "string", "description": "Absolute path of the file to send."},
                "note": {"type": "string", "description": "Optional: what it is, shown with the download."},
            },
            "required": ["path"],
        },
    },
]


def check_media(args):
    path = args.get("path")
    if not isinstance(path, str) or not path:
        return "`path` is required."
    if not os.path.isabs(path):
        return "`path` must be absolute (e.g. %s)." % os.path.abspath(path)
    if not os.path.isfile(path):
        return "No such file: %s" % path
    ext = os.path.splitext(path)[1].lower()
    size = os.path.getsize(path)
    if ext in IMAGE_EXT:
        if size > MAX_IMAGE:
            return "The image is %d MB; the limit is 25 MB." % (size // (1024 * 1024))
        kind = "image"
    elif ext in VIDEO_EXT:
        if size > MAX_VIDEO:
            return "The video is %d MB; the limit is 500 MB." % (size // (1024 * 1024))
        kind = "video"
    else:
        import mimetypes   # on use, like the two below: this process idles for hours
        guess = mimetypes.guess_type(path)[0] or "unknown type"
        return ("Not a supported image or video (%s, %s). Images: %s. Videos: %s."
                % (ext or "no extension", guess, ", ".join(sorted(IMAGE_EXT)), ", ".join(sorted(VIDEO_EXT))))
    return None, kind, size


# What an agent shows is kept: screenshots usually sit in /tmp, which the
# machine empties at every boot, and the chat reads a card's file again each
# time it's drawn — after a restart the card had nothing left to show. A
# copy per shown path (the chat falls back to it; same naming on the host,
# DisplayKeep.path), the oldest dropped past the budget.
KEEP_DIR = "/home/ubuntu/.bromure/display"
KEEP_BUDGET = 2 * 1024 * 1024 * 1024
KEEP_MAX_FILE = 512 * 1024 * 1024


def kept_path(path):
    import hashlib
    digest = hashlib.sha256(path.encode("utf-8")).hexdigest()[:32]
    return os.path.join(KEEP_DIR, digest + os.path.splitext(path)[1].lower())


def keep(path):
    import shutil
    try:
        if os.path.getsize(path) > KEEP_MAX_FILE:
            return
        os.makedirs(KEEP_DIR, exist_ok=True)
        dst = kept_path(path)
        if os.path.realpath(path) == os.path.realpath(dst):
            return
        tmp = dst + ".tmp"
        shutil.copyfile(path, tmp)
        os.replace(tmp, dst)
        files = []
        for name in os.listdir(KEEP_DIR):
            full = os.path.join(KEEP_DIR, name)
            if os.path.isfile(full) and not name.endswith(".tmp"):
                st = os.stat(full)
                files.append((st.st_mtime, st.st_size, full))
        total = 0
        for _, size, full in sorted(files, reverse=True):
            total += size
            if total > KEEP_BUDGET and full != dst:
                os.remove(full)
    except OSError:
        pass   # best effort: the card still reads the original


def check_chart(args):
    spec = args.get("spec")
    if isinstance(spec, str):
        try:
            spec = json.loads(spec)
        except ValueError as e:
            return "`spec` isn't valid JSON: %s" % e
    if not isinstance(spec, dict):
        return "`spec` must be a Vega-Lite specification (a JSON object)."
    if len(json.dumps(spec)) > MAX_SPEC:
        return "The spec is over 2 MB; aggregate or sample the data first."
    known = ("mark", "layer", "concat", "hconcat", "vconcat", "facet", "repeat", "spec")
    if not any(k in spec for k in known):
        return "That doesn't look like a Vega-Lite spec (no mark, layer, concat, facet or repeat)."

    def urls(node):
        if isinstance(node, dict):
            d = node.get("data")
            if isinstance(d, dict) and "url" in d:
                return True
            return any(urls(v) for v in node.values())
        if isinstance(node, list):
            return any(urls(v) for v in node)
        return False

    if urls(spec):
        return "Put the data inline (data.values): the chart renders offline and can't load URLs."
    return None


def check_send(args):
    path = args.get("path")
    if not isinstance(path, str) or not path:
        return "`path` is required."
    if not os.path.isabs(path):
        return "`path` must be absolute (e.g. %s)." % os.path.abspath(path)
    if os.path.isdir(path):
        return "That's a folder: archive it first (e.g. tar czf /tmp/x.tgz -C %s .) and send the archive." % path
    if not os.path.isfile(path):
        return "No such file: %s" % path
    if not os.access(path, os.R_OK):
        return "Can't read %s." % path
    size = os.path.getsize(path)
    if size > MAX_SEND:
        return "The file is %d GB; the limit is 16 GB." % (size // (1024 ** 3))
    return None, size


def human(n):
    for unit in ("bytes", "KB", "MB", "GB"):
        if n < 1024 or unit == "GB":
            return ("%d %s" % (n, unit)) if unit == "bytes" else ("%.1f %s" % (n, unit))
        n /= 1024.0


MOD_SCHEMA = next(t["inputSchema"] for t in TOOLS if t["name"] == "show_mod")


def check_mod(obj, schema):
    kind = schema["type"]
    if kind == "object":
        fields = schema["properties"]
        return (isinstance(obj, dict) and all(k in obj for k in schema["required"])
                and all(k in fields and check_mod(v, fields[k]) for k, v in obj.items()))
    if kind == "array":
        return (isinstance(obj, list) and schema.get("minItems", 0) <= len(obj) <= schema["maxItems"]
                and all(check_mod(v, schema["items"]) for v in obj))
    if kind == "number":
        return type(obj) in (int, float) and schema["minimum"] <= obj <= schema["maximum"] and math.isfinite(obj)
    if kind == "integer":
        return type(obj) is int and schema["minimum"] <= obj <= schema["maximum"]
    return (isinstance(obj, str) and obj.strip() and len(obj) <= schema.get("maxLength", 500)
            and ("enum" not in schema or obj in schema["enum"])
            and ("pattern" not in schema or re.fullmatch(schema["pattern"], obj)))


def valid_widgets(widgets):
    ids, boxes = set(), set()
    for w in widgets:
        kind, key = w["kind"], w.get("id")
        if ("parent" in w and w["parent"] not in boxes) or (key and key in ids):
            return False
        if key:
            ids.add(key)
        if kind in ("box", "input", "select", "tabs") and not key:
            return False
        if kind == "box":
            boxes.add(key)
        elif kind in ("raster", "heatmap"):
            size = len(w.get("columns", [])) * len(w.get("labels", []))
            if not size or len(w.get("values", [])) != size:
                return False
        elif kind in ("select", "tabs"):
            if not w.get("options") or ("value" in w and w["value"] not in w["options"]):
                return False
        elif kind == "button":
            if not all(w.get(k) for k in ("label","target","value")):
                return False
        elif kind == "link":
            if not w.get("href"):
                return False
        elif kind != "input" and not w.get("text"):
            return False
        if kind == "image" and not w["text"].startswith("data:image/png;base64,"):
            return False
        if kind == "table" and (not w.get("columns") or "values" in w):
            return False
    return True


def valid_diagram(chart):
    if "labels" in chart or "series" in chart:
        return False
    pending = {}
    flow = chart["kind"] == "sankey"
    if flow:
        if "tasks" in chart or not chart.get("links"):
            return False
        for link in chart["links"]:
            pending.setdefault(link["source"], set())
            pending.setdefault(link["target"], set()).add(link["source"])
        if len(pending) > 40:
            return False
    else:
        if "links" in chart or not chart.get("tasks"):
            return False
        for task in chart["tasks"]:
            deps = task.get("dependsOn", [])
            if task["name"] in pending or len(set(deps)) != len(deps):
                return False
            pending[task["name"]] = set(deps)
            for key in ["start", "end"]:
                value = task[key]
                if not re.fullmatch(r"[1-9][0-9]{3}-[0-9]{2}-[0-9]{2}", value):
                    return False
                try:
                    datetime.date.fromisoformat(value)
                except ValueError:
                    return False
            if task["start"] > task["end"]:
                return False
    for _ in range(8 if flow else 64):
        ready = {name for name, deps in pending.items() if not deps}
        if not ready:
            return False
        pending = {name: deps - ready for name, deps in pending.items() if name not in ready}
        if not pending:
            return True
    return False


def call(name, args):
    if name == "show_mod":
        if len(json.dumps(args, ensure_ascii=False).encode("utf-8")) > 65536 or not check_mod(args, MOD_SCHEMA):
            return "Invalid panel. Check show_mod field types, chart values and size limits.", True
        if not any(args.get(k) for k in ("rows", "note", "charts", "media", "files", "widgets")):
            return "Provide a widget, row, note, chart, media item or file.", True
        if not valid_widgets(args.get("widgets", [])):
            return "Invalid widget. Check IDs, parents, control options and matrix dimensions.", True
        for chart in args.get("charts", []):
            if chart["kind"] in ("sankey", "gantt"):
                if not valid_diagram(chart):
                    return "Check links or tasks, valid dates, referenced names and cycles. Use at most 40 nodes and 8 flow stages.", True
                continue
            if not chart.get("labels") or not chart.get("series") or "links" in chart or "tasks" in chart:
                return "This chart needs labels and series only.", True
            labels = chart["labels"]
            series = chart["series"]
            if len(set(labels)) != len(labels) or len({s["name"] for s in series}) != len(series):
                return "Use unique chart labels and unique series names.", True
            if any(len(s["values"]) != len(labels) for s in series):
                return "Every series needs one number per label.", True
            if chart["kind"] == "donut" and (len(series) != 1 or min(series[0]["values"]) < 0 or max(series[0]["values"]) <= 0):
                return "A donut needs one series, with no negative value and at least one above zero. Compare several series with bars.", True
        paths = []
        for key, check in (("media", check_media), ("files", check_send)):
            for entry in args.get(key, []):
                path = entry["path"]
                if "\0" in path or path.startswith("//") or ".." in path.split("/"):
                    return "Use a normalized absolute workspace path.", True
                result = check(entry)
                if isinstance(result, str):
                    return result, True
                paths.append(path)
        for path in set(paths):
            keep(path)
        return "Panel published. Use the same id to update the pinned version.", False
    if name == "send_file":
        r = check_send(args)
        if isinstance(r, str):
            return r, True
        _, size = r
        keep(args["path"])
        return ("Offered to the user in the chat as a download: %s (%s). They save it on "
                "their own computer from there." % (os.path.basename(args["path"]), human(size))), False
    if name == "show_media":
        r = check_media(args)
        if isinstance(r, str):
            return r, True
        _, kind, size = r
        keep(args["path"])
        return ("Shown to the user in the chat: the %s %s (%d KB). They can pop it out into a window."
                % (kind, args["path"], max(1, size // 1024))), False
    if name == "show_chart":
        err = check_chart(args)
        if err:
            return err, True
        return "Shown to the user in the chat as an interactive chart. They can pop it out into a window.", False
    return "Unknown tool: %s" % name, True


def answer(msg):
    method = msg.get("method")
    if method == "initialize":
        return {"protocolVersion": PROTOCOL,
                "serverInfo": {"name": "bromure-display", "version": "1"},
                "capabilities": {"tools": {"listChanged": False}},
                "instructions": INSTRUCTIONS}
    if method == "ping":
        return {}
    if method == "tools/list":
        return {"tools": TOOLS}
    if method == "tools/call":
        p = msg.get("params") or {}
        text, is_error = call(p.get("name"), p.get("arguments") or {})
        out = {"content": [{"type": "text", "text": text}]}
        if is_error:
            out["isError"] = True
        return out
    raise LookupError(method)


def main():
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except ValueError:
            continue
        if "id" not in msg:
            continue   # a notification (notifications/initialized, …)
        try:
            reply = {"jsonrpc": "2.0", "id": msg["id"], "result": answer(msg)}
        except LookupError:
            reply = {"jsonrpc": "2.0", "id": msg["id"],
                     "error": {"code": -32601, "message": "Method not found"}}
        except Exception as e:   # never die on one bad call
            reply = {"jsonrpc": "2.0", "id": msg["id"],
                     "error": {"code": -32603, "message": str(e)}}
        sys.stdout.write(json.dumps(reply) + "\n")
        sys.stdout.flush()


if __name__ == "__main__":
    main()
