package display

import (
	"encoding/json"
	"errors"
	"math"
	"regexp"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

// modSchema is show_mod's input schema, from the catalog.
var modSchema = sync.OnceValue(func() map[string]any {
	var tools []struct {
		Name        string         `json:"name"`
		InputSchema map[string]any `json:"inputSchema"`
	}
	if err := json.Unmarshal(toolsJSON, &tools); err != nil {
		panic("display: bad embedded catalog: " + err.Error())
	}
	for _, t := range tools {
		if t.Name == "show_mod" {
			return t.InputSchema
		}
	}
	panic("display: no show_mod in the embedded catalog")
})

// fits is check_mod: `v` against the part of JSON Schema the catalog uses.
func fits(v any, schema map[string]any) bool {
	num := func(k string, def float64) float64 {
		if n, ok := schema[k].(float64); ok {
			return n
		}
		return def
	}
	switch schema["type"] {
	case "object":
		obj, ok := v.(map[string]any)
		if !ok {
			return false
		}
		required, _ := schema["required"].([]any)
		for _, k := range required {
			if _, has := obj[k.(string)]; !has {
				return false
			}
		}
		fields, _ := schema["properties"].(map[string]any)
		for k, x := range obj {
			f, known := fields[k].(map[string]any)
			if !known || !fits(x, f) {
				return false
			}
		}
		return true
	case "array":
		list, ok := v.([]any)
		if !ok || float64(len(list)) < num("minItems", 0) || float64(len(list)) > num("maxItems", 0) {
			return false
		}
		item, _ := schema["items"].(map[string]any)
		for _, x := range list {
			if !fits(x, item) {
				return false
			}
		}
		return true
	case "number", "integer":
		n, ok := v.(float64)
		return ok && n >= num("minimum", 0) && n <= num("maximum", 0) &&
			(schema["type"] == "number" || n == math.Trunc(n))
	}
	s, ok := v.(string)
	if !ok || strings.TrimSpace(s) == "" || float64(utf8.RuneCountInString(s)) > num("maxLength", 500) {
		return false
	}
	if enum, has := schema["enum"].([]any); has {
		found := false
		for _, e := range enum {
			found = found || e == s
		}
		if !found {
			return false
		}
	}
	if p, has := schema["pattern"].(string); has {
		return regexp.MustCompile(p).MatchString(s) // each is anchored both ends
	}
	return true
}

func objects(v any) []map[string]any {
	list, _ := v.([]any)
	out := make([]map[string]any, 0, len(list))
	for _, x := range list {
		if o, ok := x.(map[string]any); ok {
			out = append(out, o)
		}
	}
	return out
}

func str(o map[string]any, k string) string { s, _ := o[k].(string); return s }
func size(o map[string]any, k string) int   { l, _ := o[k].([]any); return len(l) }
func has(o map[string]any, k string) bool   { _, ok := o[k]; return ok }

// unique: every name in `names` is there once.
func unique(names []string) bool {
	seen := map[string]bool{}
	for _, n := range names {
		if seen[n] {
			return false
		}
		seen[n] = true
	}
	return true
}

func texts(v any) []string {
	list, _ := v.([]any)
	out := make([]string, 0, len(list))
	for _, x := range list {
		s, _ := x.(string)
		out = append(out, s)
	}
	return out
}

func checkMod(args map[string]any) error {
	data, err := json.Marshal(args)
	if err != nil || len(data) > 65536 || !fits(args, modSchema()) {
		return errors.New("Invalid panel. Check show_mod field types, chart values and size limits.")
	}
	if str(args, "note") == "" && size(args, "rows")+size(args, "charts")+size(args, "media")+size(args, "files")+size(args, "widgets") == 0 {
		return errors.New("Provide a widget, row, note, chart, media item or file.")
	}
	if !validWidgets(objects(args["widgets"])) {
		return errors.New("Invalid widget. Check IDs, parents, control options and matrix dimensions.")
	}
	for _, c := range objects(args["charts"]) {
		kind := str(c, "kind")
		if kind == "sankey" || kind == "gantt" {
			if !validDiagram(c, kind == "sankey") {
				return errors.New("Check links or tasks, valid dates, referenced names and cycles. Use at most 40 nodes and 8 flow stages.")
			}
			continue
		}
		if size(c, "labels") == 0 || size(c, "series") == 0 || has(c, "links") || has(c, "tasks") {
			return errors.New("This chart needs labels and series only.")
		}
		series := objects(c["series"])
		names := []string{}
		for _, s := range series {
			names = append(names, str(s, "name"))
		}
		if !unique(texts(c["labels"])) || !unique(names) {
			return errors.New("Use unique chart labels and unique series names.")
		}
		for _, s := range series {
			if size(s, "values") != size(c, "labels") {
				return errors.New("Every series needs one number per label.")
			}
		}
		if kind == "donut" {
			ok, top := len(series) == 1, 0.0
			for _, v := range series[0]["values"].([]any) {
				n := v.(float64)
				ok, top = ok && n >= 0, max(top, n)
			}
			if !ok || top <= 0 {
				return errors.New("A donut needs one series, with no negative value and at least one above zero. Compare several series with bars.")
			}
		}
	}
	for _, k := range []string{"media", "files"} {
		for _, f := range objects(args[k]) {
			p := str(f, "path")
			bad := strings.Contains(p, "\x00") || strings.HasPrefix(p, "//")
			for _, part := range strings.Split(p, "/") {
				bad = bad || part == ".."
			}
			if bad {
				return errors.New("Use a normalized absolute path.")
			}
		}
	}
	return nil
}

func validWidgets(widgets []map[string]any) bool {
	ids, boxes := map[string]bool{}, map[string]bool{}
	for _, w := range widgets {
		kind, id := str(w, "kind"), str(w, "id")
		if (has(w, "parent") && !boxes[str(w, "parent")]) || (id != "" && ids[id]) {
			return false
		}
		if id != "" {
			ids[id] = true
		}
		switch kind {
		case "box", "input", "select", "tabs":
			if id == "" {
				return false
			}
		}
		switch kind {
		case "box":
			boxes[id] = true
		case "raster", "heatmap":
			cells := size(w, "columns") * size(w, "labels")
			if cells == 0 || size(w, "values") != cells {
				return false
			}
		case "select", "tabs":
			known := !has(w, "value")
			for _, o := range texts(w["options"]) {
				known = known || o == str(w, "value")
			}
			if size(w, "options") == 0 || !known {
				return false
			}
		case "button":
			if str(w, "label") == "" || str(w, "target") == "" || str(w, "value") == "" {
				return false
			}
		case "link":
			if str(w, "href") == "" {
				return false
			}
		case "input":
		default:
			if str(w, "text") == "" {
				return false
			}
		}
		if kind == "image" && !strings.HasPrefix(str(w, "text"), "data:image/png;base64,") {
			return false
		}
		if kind == "table" && (size(w, "columns") == 0 || has(w, "values")) {
			return false
		}
	}
	return true
}

var year4 = regexp.MustCompile(`^[1-9]`)

func validDiagram(c map[string]any, flow bool) bool {
	if has(c, "labels") || has(c, "series") {
		return false
	}
	pending := map[string]map[string]bool{}
	node := func(n string) map[string]bool {
		if pending[n] == nil {
			pending[n] = map[string]bool{}
		}
		return pending[n]
	}
	stages := 64
	if flow {
		stages = 8
		if has(c, "tasks") || size(c, "links") == 0 {
			return false
		}
		for _, l := range objects(c["links"]) {
			node(str(l, "source"))
			node(str(l, "target"))[str(l, "source")] = true
		}
		if len(pending) > 40 {
			return false
		}
	} else {
		if has(c, "links") || size(c, "tasks") == 0 {
			return false
		}
		for _, t := range objects(c["tasks"]) {
			name, deps := str(t, "name"), texts(t["dependsOn"])
			if pending[name] != nil || !unique(deps) {
				return false
			}
			for _, d := range deps {
				node(name)[d] = true
			}
			node(name)
			for _, k := range []string{"start", "end"} {
				if _, err := time.Parse("2006-01-02", str(t, k)); err != nil || !year4.MatchString(str(t, k)) {
					return false
				}
			}
			if str(t, "start") > str(t, "end") {
				return false
			}
		}
	}
	// Take off what waits for nothing, stage by stage: what's left is a cycle,
	// a name nobody has, or too deep.
	for ; stages > 0 && len(pending) > 0; stages-- {
		var ready []string
		for n, deps := range pending {
			if len(deps) == 0 {
				ready = append(ready, n)
			}
		}
		for _, n := range ready {
			delete(pending, n)
		}
		for _, deps := range pending {
			for _, n := range ready {
				delete(deps, n)
			}
		}
	}
	return len(pending) == 0
}
