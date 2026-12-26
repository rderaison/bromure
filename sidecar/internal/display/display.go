// Package display is `bromure-sidecar __mcp-display`: the stdio MCP server
// that lets an agent on this machine show the user a picture, a video, a
// chart or a mod in the chat, or hand them a file. The tools a workspace has
// (Sources/AgentCoding/Resources/vm-setup/bromure-display-mcp.py), in Go.
// Nothing is sent from here: the chat draws the call from the agent's
// transcript and reads the file over the machine's own file route. This only
// checks the call, so a bad one fails to the agent instead of showing the
// user a broken card.
package display

import (
	"bufio"
	"bytes"
	"crypto/sha256"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/rderaison/bromure/sidecar/internal/logx"
	"github.com/rderaison/bromure/sidecar/internal/vpath"
)

// Both written by scripts/gen-display-catalog.py from the workspace's script.
//
//go:embed catalog_instructions.txt
var instructions string

//go:embed catalog_tools.json
var toolsJSON []byte

const (
	maxImage    = 25 << 20
	maxVideo    = 500 << 20
	maxSpec     = 2 << 20
	maxSend     = 16 << 30
	keepMaxFile = 512 << 20
	keepBudget  = 2 << 30
)

var (
	imageExt = []string{".bmp", ".gif", ".heic", ".heif", ".jpeg", ".jpg", ".png", ".tif", ".tiff", ".webp"}
	videoExt = []string{".m4v", ".mov", ".mp4"}
)

// windowsPaths is what an agent on Windows is told besides: the chat takes
// POSIX paths only, and vpath reads them back.
const windowsPaths = " This is a Windows machine: write every path POSIX style, as Git Bash does (/c/Users/me/shot.png for C:\\Users\\me\\shot.png)."

type server struct{ m *vpath.Mapper }

// Run serves stdin to stdout until the agent goes.
func Run() int {
	logx.Quiet() // stdout is the MCP stream; keep stderr clean too
	(&server{vpath.Default()}).serve(os.Stdin, os.Stdout)
	return 0
}

func (s *server) serve(in io.Reader, out io.Writer) {
	r := bufio.NewReader(in)
	for {
		line, err := r.ReadBytes('\n')
		if reply := s.answer(line); reply != nil {
			var b bytes.Buffer
			enc := json.NewEncoder(&b) // ends the line itself
			enc.SetEscapeHTML(false)
			if enc.Encode(reply) == nil {
				if _, werr := out.Write(b.Bytes()); werr != nil {
					return
				}
			}
		}
		if err != nil {
			return
		}
	}
}

// answer is the reply to one JSON-RPC message; nil for a notification.
func (s *server) answer(line []byte) map[string]any {
	var msg struct {
		ID     json.RawMessage `json:"id"`
		Method string          `json:"method"`
		Params struct {
			Name      string         `json:"name"`
			Arguments map[string]any `json:"arguments"`
		} `json:"params"`
	}
	if json.Unmarshal(line, &msg) != nil || msg.ID == nil {
		return nil
	}
	result := func(v any) map[string]any { return map[string]any{"jsonrpc": "2.0", "id": msg.ID, "result": v} }
	switch msg.Method {
	case "initialize":
		text := instructions
		if s.m.Windows {
			text += windowsPaths
		}
		return result(map[string]any{
			"protocolVersion": "2025-03-26",
			"serverInfo":      map[string]any{"name": "bromure-display", "version": "1"},
			"capabilities":    map[string]any{"tools": map[string]any{"listChanged": false}},
			"instructions":    text,
		})
	case "ping":
		return result(map[string]any{})
	case "tools/list":
		return result(map[string]any{"tools": json.RawMessage(toolsJSON)})
	case "tools/call":
		text, err := s.call(msg.Params.Name, msg.Params.Arguments)
		if err != nil {
			return result(map[string]any{"content": []any{map[string]any{"type": "text", "text": err.Error()}}, "isError": true})
		}
		return result(map[string]any{"content": []any{map[string]any{"type": "text", "text": text}}})
	}
	return map[string]any{"jsonrpc": "2.0", "id": msg.ID,
		"error": map[string]any{"code": -32601, "message": "Method not found"}}
}

func (s *server) call(name string, args map[string]any) (string, error) {
	switch name {
	case "show_media":
		p, kind, size, err := s.media(args)
		if err != nil {
			return "", err
		}
		s.keep(p, keepBudget)
		return fmt.Sprintf("Shown to the user in the chat: the %s %s (%d KB). They can pop it out into a window.", kind, p, max(1, size/1024)), nil
	case "send_file":
		p, size, err := s.sendable(args)
		if err != nil {
			return "", err
		}
		s.keep(p, keepBudget)
		return fmt.Sprintf("Offered to the user in the chat as a download: %s (%s). They save it on their own computer from there.", path.Base(p), human(size)), nil
	case "show_chart":
		if err := checkChart(args); err != nil {
			return "", err
		}
		return "Shown to the user in the chat as an interactive chart. They can pop it out into a window.", nil
	case "show_mod":
		if err := checkMod(args); err != nil {
			return "", err
		}
		paths := map[string]bool{}
		for _, m := range objects(args["media"]) {
			p, _, _, err := s.media(m)
			if err != nil {
				return "", err
			}
			paths[p] = true
		}
		for _, f := range objects(args["files"]) {
			p, _, err := s.sendable(f)
			if err != nil {
				return "", err
			}
			paths[p] = true
		}
		for p := range paths {
			s.keep(p, keepBudget)
		}
		return "Panel published. Use the same id to update the pinned version.", nil
	}
	return "", fmt.Errorf("Unknown tool: %s", name)
}

// file is a regular file's path as given, and its size.
func (s *server) file(args map[string]any) (string, int64, error) {
	p, _ := args["path"].(string)
	if p == "" {
		return "", 0, errors.New("`path` is required.")
	}
	if !strings.HasPrefix(p, "/") || strings.HasPrefix(p, "//") {
		return "", 0, fmt.Errorf("`path` must be absolute (e.g. %s).", s.posix(p))
	}
	real, err := s.m.ToReal(p)
	if err != nil {
		return "", 0, fmt.Errorf("%s: %v", p, err)
	}
	st, err := os.Stat(real)
	if err != nil {
		return "", 0, fmt.Errorf("No such file: %s", p)
	}
	if st.IsDir() {
		return "", 0, fmt.Errorf("That's a folder: archive it first (e.g. tar czf /tmp/x.tgz -C %s .) and send the archive.", p)
	}
	if !st.Mode().IsRegular() {
		return "", 0, fmt.Errorf("Not a regular file: %s", p)
	}
	f, err := os.Open(real)
	if err != nil {
		return "", 0, fmt.Errorf("Can't read %s.", p)
	}
	f.Close()
	return p, st.Size(), nil
}

// posix is `p` as the agent should have written it.
func (s *server) posix(p string) string {
	if !s.m.Windows {
		abs, err := filepath.Abs(p)
		if err != nil {
			return "/path/to/file"
		}
		return abs
	}
	p = strings.ReplaceAll(p, `\`, "/")
	if len(p) >= 3 && p[1] == ':' && p[2] == '/' {
		return "/" + strings.ToLower(p[:1]) + p[2:]
	}
	return "/c/Users/me/" + path.Base(p)
}

func (s *server) media(args map[string]any) (string, string, int64, error) {
	p, size, err := s.file(args)
	if err != nil {
		return "", "", 0, err
	}
	ext := strings.ToLower(path.Ext(p))
	for _, k := range []struct {
		kind  string
		exts  []string
		limit int64
	}{{"image", imageExt, maxImage}, {"video", videoExt, maxVideo}} {
		for _, e := range k.exts {
			if e != ext {
				continue
			}
			if size > k.limit {
				return "", "", 0, fmt.Errorf("The %s is %d MB; the limit is %d MB.", k.kind, size>>20, k.limit>>20)
			}
			return p, k.kind, size, nil
		}
	}
	if ext == "" {
		ext = "no extension"
	}
	return "", "", 0, fmt.Errorf("Not a supported image or video (%s). Images: %s. Videos: %s.",
		ext, strings.Join(imageExt, ", "), strings.Join(videoExt, ", "))
}

func (s *server) sendable(args map[string]any) (string, int64, error) {
	p, size, err := s.file(args)
	if err == nil && size > maxSend {
		err = fmt.Errorf("The file is %d GB; the limit is 16 GB.", size>>30)
	}
	return p, size, err
}

func checkChart(args map[string]any) error {
	spec := args["spec"]
	if text, ok := spec.(string); ok {
		spec = nil
		if err := json.Unmarshal([]byte(text), &spec); err != nil {
			return fmt.Errorf("`spec` isn't valid JSON: %v", err)
		}
	}
	obj, ok := spec.(map[string]any)
	if !ok {
		return errors.New("`spec` must be a Vega-Lite specification (a JSON object).")
	}
	if data, err := json.Marshal(obj); err != nil || len(data) > maxSpec {
		return errors.New("The spec is over 2 MB; aggregate or sample the data first.")
	}
	known := false
	for _, k := range []string{"mark", "layer", "concat", "hconcat", "vconcat", "facet", "repeat", "spec"} {
		_, has := obj[k]
		known = known || has
	}
	if !known {
		return errors.New("That doesn't look like a Vega-Lite spec (no mark, layer, concat, facet or repeat).")
	}
	if loadsURL(obj) {
		return errors.New("Put the data inline (data.values): the chart renders offline and can't load URLs.")
	}
	return nil
}

func loadsURL(node any) bool {
	switch n := node.(type) {
	case map[string]any:
		if d, ok := n["data"].(map[string]any); ok {
			if _, has := d["url"]; has {
				return true
			}
		}
		for _, v := range n {
			if loadsURL(v) {
				return true
			}
		}
	case []any:
		for _, v := range n {
			if loadsURL(v) {
				return true
			}
		}
	}
	return false
}

func human(n int64) string {
	if n < 1024 {
		return fmt.Sprintf("%d bytes", n)
	}
	v := float64(n) / 1024
	for _, unit := range []string{"KB", "MB"} {
		if v < 1024 {
			return fmt.Sprintf("%.1f %s", v, unit)
		}
		v /= 1024
	}
	return fmt.Sprintf("%.1f GB", v)
}

// --- the kept copy ----------------------------------------------------------

// keptPath is where the chat looks once the original is gone (a screenshot in
// the temporary folder): DisplayKeep.path, under this machine's home.
func (s *server) keptPath(p string) string {
	sum := sha256.Sum256([]byte(p))
	return filepath.Join(s.m.Home, ".bromure", "display", hex.EncodeToString(sum[:])[:32]+strings.ToLower(path.Ext(p)))
}

// keep is best effort: the card still reads the original. The oldest copies go
// past budget.
func (s *server) keep(p string, budget int64) {
	src, err := s.m.ToReal(p)
	if err != nil {
		return
	}
	dst := s.keptPath(p)
	st, err := os.Stat(src)
	if err != nil || st.Size() > keepMaxFile {
		return
	}
	if d, err := os.Stat(dst); err == nil && os.SameFile(st, d) {
		return
	}
	dir := filepath.Dir(dst)
	if os.MkdirAll(dir, 0o700) != nil || copyTo(src, dst) != nil {
		return
	}
	items, _ := os.ReadDir(dir)
	type kept struct {
		path string
		at   time.Time
		size int64
	}
	var all []kept
	for _, it := range items {
		if info, err := it.Info(); err == nil && info.Mode().IsRegular() && !strings.HasSuffix(it.Name(), ".tmp") {
			all = append(all, kept{filepath.Join(dir, it.Name()), info.ModTime(), info.Size()})
		}
	}
	// The one just kept counts as the newest: a copy made in the same clock
	// tick as another (Windows' is ~0.5 ms) can carry the same time.
	sort.Slice(all, func(i, j int) bool {
		if (all[i].path == dst) != (all[j].path == dst) {
			return all[i].path == dst
		}
		return all[i].at.After(all[j].at)
	})
	var total int64
	for _, k := range all {
		total += k.size
		if total > budget && k.path != dst {
			_ = os.Remove(k.path)
		}
	}
}

func copyTo(src, dst string) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	tmp, err := os.CreateTemp(filepath.Dir(dst), "*.tmp") // 0600
	if err != nil {
		return err
	}
	_, err = io.Copy(tmp, in)
	if cerr := tmp.Close(); err == nil {
		err = cerr
	}
	if err == nil {
		err = os.Rename(tmp.Name(), dst)
	}
	if err != nil {
		_ = os.Remove(tmp.Name())
	}
	return err
}
