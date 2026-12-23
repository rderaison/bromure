package muse

import (
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

// The cases the Mac Sidecar and the guest's script answer alike.
func TestMirrorFixture(t *testing.T) {
	data, err := os.ReadFile("../../../Tests/Fixtures/protocol/muse-hook.json")
	if err != nil {
		t.Fatal(err)
	}
	var f struct {
		Folder string
		Cases  []struct {
			Name     string
			Env      map[string]string
			Event    map[string]any
			Messages []any
			Signal   string
		}
	}
	if err := json.Unmarshal(data, &f); err != nil {
		t.Fatal(err)
	}
	root := t.TempDir()
	seen := 0
	for _, c := range f.Cases {
		name, _ := c.Event["hook_event_name"].(string)
		sid, _ := c.Event["session_id"].(string)
		cwd, _ := c.Event["cwd"].(string)
		follows := Follows(name, c.Event, func(k string) string { return c.Env[k] })
		got := ""
		if follows {
			got = signal(name)
		}
		if got != c.Signal {
			t.Errorf("%s: signal %q, want %q", c.Name, got, c.Signal)
		}
		if !follows {
			if len(c.Messages) > 0 {
				t.Errorf("%s: left out", c.Name)
			}
			continue
		}
		p := Append(name, c.Event, sid, cwd, root)
		if p != filepath.Join(root, f.Folder, sid+".jsonl") {
			t.Fatalf("%s: %q", c.Name, p)
		}
		data, _ := os.ReadFile(p)
		lines := strings.Split(strings.TrimSpace(string(data)), "\n")
		if len(data) == 0 {
			lines = nil
		}
		var added []any
		for _, l := range lines[seen:] {
			var m map[string]any
			if err := json.Unmarshal([]byte(l), &m); err != nil {
				t.Fatal(err)
			}
			added = append(added, m["message"])
		}
		if len(added)+len(c.Messages) > 0 && !reflect.DeepEqual(added, c.Messages) {
			t.Errorf("%s: %v, want %v", c.Name, added, c.Messages)
		}
		seen = len(lines)
	}
}

func TestFlags(t *testing.T) {
	theirs := map[string]any{"hooks": []any{map[string]any{"type": "command", "command": "say done"}}}
	f := Flags(map[string]any{"hooks": map[string]any{"Stop": []any{theirs}},
		"mcpServers": map[string]any{"browser": map[string]any{"command": "mine"}}}, "/a b/bromure-sidecar", "3")
	got := map[string]string{}
	for i := 0; i < len(f); i += 2 {
		k, v, _ := strings.Cut(f[i+1], "=")
		if f[i] != "-c" || !json.Valid([]byte(v)) {
			t.Fatalf("%q", f[i:i+2])
		}
		got[k] = v
	}
	if want := `[{"hooks":[{"command":"say done","type":"command"}]},{"hooks":[{"command":"\"/a b/bromure-sidecar\" __hook-muse Stop 3","type":"command"}]}]`; got["hooks.Stop"] != want {
		t.Errorf("Stop: %s", got["hooks.Stop"])
	}
	if got["mcpServers.browser"] != "" {
		t.Error("the user's own browser server was replaced")
	}
	if want := `{"args":["__mcp-delegation"],"command":"/a b/bromure-sidecar","env":{"BROMURE_WINDOW":"${BROMURE_WINDOW}"}}`; got["mcpServers.delegation"] != want {
		t.Errorf("delegation: %s", got["mcpServers.delegation"])
	}
	if len(got) != len(Events)+2 {
		t.Errorf("%d settings", len(got))
	}
}

func TestReleaseInfo(t *testing.T) {
	dir := t.TempDir()
	info := `{"channel":"muse-stable","version":"1.5.4-R11531.1"}`
	if err := os.WriteFile(filepath.Join(dir, ".muse-release-info.json"), []byte(info), 0o600); err != nil {
		t.Fatal(err)
	}
	if got := ReleaseInfo(filepath.Join(dir, "muse-bin-1.5.4-R11531.1.exe")); got != info {
		t.Errorf("%q", got)
	}
	if got := ReleaseInfo(filepath.Join(dir, "muse-bin-1.5.3.exe")); got != "" {
		t.Errorf("another version's: %q", got)
	}
}
