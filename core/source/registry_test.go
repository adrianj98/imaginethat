package source_test

import (
	"context"
	"fmt"
	"testing"

	"github.com/adrianm/imagethat/core/source"
)

type fakeType struct{ info source.TypeInfo }

func (f fakeType) Info() source.TypeInfo  { return f.info }
func (f fakeType) Fields() []source.Field { return nil }
func (f fakeType) Connect(context.Context, source.Config, source.Host) (source.Source, error) {
	return newFake(), nil
}

func TestRegistry(t *testing.T) {
	// Unique IDs, so the test can run more than once in a process.
	n := typeSeq.Add(1)
	ida, idb := fmt.Sprintf("test-a-%d", n), fmt.Sprintf("test-b-%d", n)
	source.Register(fakeType{source.TypeInfo{ID: idb, Name: "B", Section: source.SectionServers, Order: 902}})
	source.Register(fakeType{source.TypeInfo{ID: ida, Name: "A", Section: source.SectionFolders, Order: 901}})

	var order []string
	for _, ty := range source.Types() {
		order = append(order, ty.Info().ID)
	}
	ia, ib := index(order, ida), index(order, idb)
	if ia < 0 || ib < 0 || ia > ib {
		t.Errorf("Types() = %v, want %s before %s", order, ida, idb)
	}
	prev := -1 << 31
	for _, ty := range source.Types() {
		if o := ty.Info().Order; o < prev {
			t.Errorf("Types() not sorted by Order: %d after %d", o, prev)
		}
		prev = ty.Info().Order
	}

	got, ok := source.Lookup(ida)
	if !ok || got.Info().Name != "A" {
		t.Errorf("Lookup(%s) = %v, %v", ida, got, ok)
	}
	if _, ok := source.Lookup("nope"); ok {
		t.Error("Lookup(nope) found a type")
	}

	defer func() {
		if recover() == nil {
			t.Error("registering a duplicate ID did not panic")
		}
	}()
	source.Register(fakeType{source.TypeInfo{ID: ida}})
}

func index(s []string, v string) int {
	for i, x := range s {
		if x == v {
			return i
		}
	}
	return -1
}
