//go:build !unix

package models

func freeSpace(string) (int64, bool) { return 0, false }
