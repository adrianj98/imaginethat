package source

import (
	"fmt"
	"sort"
	"sync"
)

var (
	regMu    sync.Mutex
	registry = map[string]Type{}
)

// Register adds t to the list of source types. It panics on a duplicate ID,
// since that is a programming error found at start-up.
func Register(t Type) {
	id := t.Info().ID
	regMu.Lock()
	defer regMu.Unlock()
	if _, dup := registry[id]; dup {
		panic(fmt.Sprintf("source: type %q registered twice", id))
	}
	registry[id] = t
}

// Types returns every registered type, ordered by TypeInfo.Order then ID.
func Types() []Type {
	regMu.Lock()
	out := make([]Type, 0, len(registry))
	for _, t := range registry {
		out = append(out, t)
	}
	regMu.Unlock()
	sort.Slice(out, func(i, j int) bool {
		a, b := out[i].Info(), out[j].Info()
		if a.Order != b.Order {
			return a.Order < b.Order
		}
		return a.ID < b.ID
	})
	return out
}

// Lookup finds a registered type by ID.
func Lookup(id string) (Type, bool) {
	regMu.Lock()
	defer regMu.Unlock()
	t, ok := registry[id]
	return t, ok
}
