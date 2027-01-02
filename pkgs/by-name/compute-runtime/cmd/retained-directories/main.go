// retained-directories creates the declared retained directories under the
// compute state root.
//
//	retained-directories ROOT MARKER ENTRIES_JSON
//	retained-directories guard UUID ROOT MARKER ENTRIES_JSON
//	retained-directories verify UUID MOUNT ENTRY_MAP_JSON
//	retained-directories approve UUID ROOT MARKER ENTRY_MAP_JSON OLD_RECEIPT_JSON NEW_CLAIM_UID
//
// ENTRIES_JSON maps each directory name to its uid, gid, and octal mode.
// Verify also requires the matching protected history file mounted at /history.
// Guarded VM entries also identify namespace, claim and pv. Only approve
// can change an established binding, after offline inspection by the operator.
package main

import (
	"encoding/json"
	"fmt"
	"os"

	"github.com/dvicory/homelab/compute-runtime/internal/retained"
)

func main() {
	if len(os.Args) > 1 {
		switch os.Args[1] {
		case "guard", "verify", "approve":
			if err := retained.Guarded(os.Args[1:]); err != nil {
				fmt.Fprintf(os.Stderr, "retained-directories: %v\n", err)
				os.Exit(1)
			}
			return
		}
	}
	if len(os.Args) != 4 {
		fmt.Fprintln(os.Stderr, "usage: retained-directories ROOT MARKER ENTRIES_JSON")
		os.Exit(64)
	}
	var entries map[string]retained.Entry
	if err := json.Unmarshal([]byte(os.Args[3]), &entries); err != nil {
		fmt.Fprintf(os.Stderr, "retained-directories: invalid entries: %v\n", err)
		os.Exit(64)
	}
	created, problems := retained.Ensure(os.Args[1], os.Args[2], entries)
	for _, name := range created {
		fmt.Printf("created %s\n", name)
	}
	for _, problem := range problems {
		fmt.Fprintf(os.Stderr, "retained-directories: %v\n", problem)
	}
	if len(problems) != 0 {
		os.Exit(1)
	}
}
