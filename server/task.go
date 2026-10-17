package main

import "seshat/internal/wire"

// CurrentDataFormatVersion is the on-disk format generation this binary reads and writes.
// It lives once per data file, in the bbolt `meta` bucket (see tenants.go), and versions the
// shape of every user's blob. Distinct from State.StateVersion, which is the per-user
// concurrency counter / ETag.
const CurrentDataFormatVersion = 2

// State is one user's tasks, as the store holds them.
type State struct {
	DataFormatVersion uint64               `json:"data_format_version"`
	StateVersion      uint64               `json:"state_version"`
	Tasks             map[string]wire.Task `json:"tasks"`
}
