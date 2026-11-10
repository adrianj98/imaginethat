package source

import "time"

// SetRemoveWait shortens how long Remove waits for copies, and returns a
// function that restores it.
func SetRemoveWait(d time.Duration) (restore func()) {
	old := removeWait
	removeWait = d
	return func() { removeWait = old }
}
