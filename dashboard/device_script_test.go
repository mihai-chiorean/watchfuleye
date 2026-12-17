package main

import (
	"strings"
	"testing"
)

const (
	casScriptPath     = "/zone/zones.json"
	casScriptBaseHash = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	casScriptNextHash = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	casScriptBaseRev  = 7777
)

func casScriptTemplate(t *testing.T) string {
	t.Helper()
	base := zoneAck{Revision: casScriptBaseRev, ContentSHA256: casScriptBaseHash}
	next := zoneAck{Revision: casScriptBaseRev + 1, ContentSHA256: casScriptNextHash}
	script, err := buildZoneSpecCASCommand(casScriptPath, base, next)
	if err != nil {
		t.Fatalf("buildZoneSpecCASCommand: %v", err)
	}
	return script
}

// TestZoneCASScriptKeepsItsLockProtocol fails when the script changes the lock
// protocol another writer of the same file would have to follow.
func TestZoneCASScriptKeepsItsLockProtocol(t *testing.T) {
	script := casScriptTemplate(t)
	for _, want := range []string{
		"'" + casScriptPath + "'",
		casScriptBaseHash,
		casScriptNextHash,
		`"7777"`,
		`mkdir -m 0775 "$lock"`,            // the lock directory
		`lock='/zone/.zones.json.lock'`,    // ".<name>.lock" next to the file
		`marker="$lock/owner.$$"`,          // the owner marker, renamed to <lock>/owner once flocked
		`printf 'dashboard flock %s %s\n'`, // "<who> flock ...": liveness is tested with flock(2)
		`flock -n 9`,
		`mv -f "$marker" "$lock/owner"`,
		`[ "$liveness" = flock ] || exit 1`, // only a flock-marked lock is ever broken
		`echo "ZONE_CAS_CONFLICT:$1" >&2; exit 73`,
		"conflict stale",
		"conflict locked",
		`"${zone_path}.bak"`, // the single last-good backup
		`[ "$lock/owner" -ef /proc/self/fd/9 ] || conflict lost_lock`,
		`mv -f "$tmp" "$zone_path"`,
	} {
		if !strings.Contains(script, want) {
			t.Errorf("the CAS script no longer contains %q", want)
		}
	}
	if strings.Count(script, casScriptBaseHash) != 1 || strings.Count(script, casScriptNextHash) != 1 {
		t.Errorf("each hash must occur exactly once")
	}
}

// TestZoneCASScriptUsesUnpredictableTempFiles: temp files are created with
// mktemp in the zone file's directory, never at a guessable ".tmp.$$" name
// another writer of that directory could plant first.
func TestZoneCASScriptUsesUnpredictableTempFiles(t *testing.T) {
	script := casScriptTemplate(t)
	for _, want := range []string{`mktemp "${zone_path}.tmp.XXXXXX"`, `mktemp "${zone_path}.bak.XXXXXX"`} {
		if !strings.Contains(script, want) {
			t.Errorf("the CAS script no longer contains %q", want)
		}
	}
	if strings.Contains(script, ".tmp.$$") || strings.Contains(script, ".bak.$$") {
		t.Error("the CAS script still uses a pid-named temp file")
	}
}
