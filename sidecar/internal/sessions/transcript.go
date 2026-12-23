package sessions

import (
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/rderaison/bromure/sidecar/internal/paths"
	"github.com/rderaison/bromure/sidecar/internal/transcripts"
	"github.com/rderaison/bromure/sidecar/internal/vpath"
)

// Transcript is the session's transcript (Claude's JSONL tail, 24 MB):
// the path its hook reported, else its conversation or the newest in the
// folder's project directory.
func (e *Engine) Transcript(id string) ([]byte, bool) { return e.transcript(id, false) }

// TranscriptExact is Transcript for an automation run's archive: only the
// conversation the session's own hooks named -- its reported path (a
// .jsonl under ~/.claude/projects, symlinks resolved) or its Claude
// session id's file -- never the folder's newest, which may be another
// conversation (CWE-200).
func (e *Engine) TranscriptExact(id string) ([]byte, bool) { return e.transcript(id, true) }

func (e *Engine) transcript(id string, exact bool) ([]byte, bool) {
	s, ok := e.Session(id)
	if !ok {
		return nil, false
	}
	hook := ""
	if s.TranscriptPath != nil {
		if r, err := vpath.Default().ToReal(*s.TranscriptPath); err == nil {
			hook = r
		}
	}
	agentID := ""
	if s.AgentTranscriptID != nil {
		agentID = *s.AgentTranscriptID
	}
	real, _ := vpath.Default().ToReal(s.Cwd)
	p := PickTranscript(hook, agentID, real, paths.Home(), s.Tool, exact)
	if p == "" {
		return nil, false
	}
	f, err := os.Open(p)
	if err != nil {
		return nil, false
	}
	defer f.Close()
	st, _ := f.Stat()
	const capBytes = 24 << 20
	if st.Size() > capBytes {
		_, _ = f.Seek(st.Size()-capBytes, 0)
	}
	data := make([]byte, 0, min64(st.Size(), capBytes))
	buf := make([]byte, 1<<20)
	for {
		n, err := f.Read(buf)
		data = append(data, buf[:n]...)
		if err != nil {
			break
		}
	}
	return data, true
}

// PickTranscript chooses a session's conversation file: the hook's path,
// else its session id's file in the folder's Claude project directory (or
// where our hook keeps Muse's and Hermes's),
// else -- not exact -- the newest there. exact also requires the hook's path
// to resolve (symlinks too) inside ~/.claude/projects as a .jsonl.
func PickTranscript(hook, agentID, cwd, home, tool string, exact bool) string {
	projects := filepath.Join(home, ".claude", "projects")
	switch tool {
	case "muse":
		projects = transcripts.MuseRoot(home)
	case "hermes":
		projects = transcripts.HermesRoot(home)
	}
	if hook != "" {
		if _, err := os.Stat(hook); err == nil && (!exact || insideJSONL(hook, projects)) {
			return hook
		}
	}
	dir := filepath.Join(projects, transcripts.ClaudeDir(cwd))
	if IsClaudeSessionID(agentID) {
		c := filepath.Join(dir, agentID+".jsonl")
		if _, err := os.Stat(c); err == nil && (!exact || insideJSONL(c, projects)) {
			return c
		}
	}
	if exact {
		return ""
	}
	return newest(dir, ".jsonl")
}

// insideJSONL: p, symlinks resolved, is a .jsonl file under root.
func insideJSONL(p, root string) bool {
	rp, err := filepath.EvalSymlinks(p)
	if err != nil {
		return false
	}
	rr, err := filepath.EvalSymlinks(root)
	if err != nil {
		return false
	}
	rel, err := filepath.Rel(rr, rp)
	if err != nil || rel == "." || strings.HasPrefix(rel, "..") || filepath.IsAbs(rel) {
		return false
	}
	st, err := os.Stat(rp)
	return err == nil && st.Mode().IsRegular() && strings.EqualFold(filepath.Ext(rp), ".jsonl")
}

// IsClaudeSessionID: a Claude session id usable as a file name (no path).
func IsClaudeSessionID(id string) bool {
	if id == "" || len(id) > 128 || id[0] == '.' {
		return false
	}
	for _, r := range id {
		if !(r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' || r == '-' || r == '_') {
			return false
		}
	}
	return true
}

func min64(a, b int64) int64 {
	if a < b {
		return a
	}
	return b
}

// newest is the most recently modified file with ext in dir.
func newest(dir, ext string) string {
	items, err := os.ReadDir(dir)
	if err != nil {
		return ""
	}
	best, bestT := "", time.Time{}
	for _, it := range items {
		if it.IsDir() || !strings.HasSuffix(it.Name(), ext) {
			continue
		}
		info, err := it.Info()
		if err != nil {
			continue
		}
		if best == "" || info.ModTime().After(bestT) {
			best, bestT = filepath.Join(dir, it.Name()), info.ModTime()
		}
	}
	return best
}
