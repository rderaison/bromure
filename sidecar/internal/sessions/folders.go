package sessions

import (
	"os"
	"path/filepath"
	"sort"
	"strings"

	"github.com/rderaison/bromure/sidecar/internal/vpath"
)

// --- folders ---------------------------------------------------------------

// Folders lists the sub-folders of a virtual path (not hidden), in
// Finder order.
func Folders(v string) []string {
	dir, err := vpath.Default().ToReal(v)
	if err != nil {
		return []string{}
	}
	items, err := os.ReadDir(dir)
	out := []string{}
	if err != nil {
		return out
	}
	for _, it := range items {
		if strings.HasPrefix(it.Name(), ".") {
			continue
		}
		full := filepath.Join(dir, it.Name())
		st, err := os.Stat(full)
		if err != nil || !st.IsDir() || isHidden(full) {
			continue
		}
		out = append(out, it.Name())
	}
	sort.Slice(out, func(i, j int) bool { return naturalLess(out[i], out[j]) })
	return out
}

// naturalLess is localizedStandardCompare's order: case-insensitive, digit
// runs compared as numbers.
func naturalLess(a, b string) bool {
	ra, rb := []rune(strings.ToLower(a)), []rune(strings.ToLower(b))
	i, j := 0, 0
	for i < len(ra) && j < len(rb) {
		if isDigit(ra[i]) && isDigit(rb[j]) {
			si := i
			for i < len(ra) && isDigit(ra[i]) {
				i++
			}
			sj := j
			for j < len(rb) && isDigit(rb[j]) {
				j++
			}
			na := strings.TrimLeft(string(ra[si:i]), "0")
			nb := strings.TrimLeft(string(rb[sj:j]), "0")
			if len(na) != len(nb) {
				return len(na) < len(nb)
			}
			if na != nb {
				return na < nb
			}
			continue
		}
		if ra[i] != rb[j] {
			return ra[i] < rb[j]
		}
		i++
		j++
	}
	if len(ra)-i != len(rb)-j {
		return len(ra)-i < len(rb)-j
	}
	return a < b
}

func isDigit(r rune) bool { return r >= '0' && r <= '9' }
