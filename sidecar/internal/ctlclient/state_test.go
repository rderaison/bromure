package ctlclient

import (
	"bytes"
	"encoding/binary"
	"testing"
)

func TestFrameValidation(t *testing.T) {
	apply := func(base state, raw string) (state, error) {
		b := binary.BigEndian.AppendUint32(nil, uint32(len(raw)+1))
		return readFrame(bytes.NewReader(append(append(b, 2), raw...)), base)
	}
	a := state{"stale": true}
	b, err := apply(a, `{"set":{"items":[true,false],"object":{"key":1}},"unset":["stale"]}`)
	if err != nil || b["stale"] != nil || a["stale"] != true {
		t.Fatal(b, err)
	}
	c, err := apply(b, `{"v":2,"ops":[[["object","key"]],[["items"],2,1,1,["updated"]]]}`)
	if err != nil || c["items"].([]any)[1] != "updated" || c["object"].(state)["key"] != nil {
		t.Fatal(c, err)
	}
	for _, bad := range []string{`{"v":3,"ops":[]}`, `{"v":2,"ops":[[["items"],9,0,1,[]]]}`, `{"v":2,"ops":[[["items",true],1]]}`, `{"v":2,"ops":[[["items",9],1]]}`, `{"v":2,"ops":[[["items",0],1],[["missing"]]]}`} {
		if _, err := apply(b, bad); err == nil {
			t.Fatal(bad)
		}
	}
	if b["items"].([]any)[0] != true || b["items"].([]any)[1] != false {
		t.Fatal("partial application")
	}
}
