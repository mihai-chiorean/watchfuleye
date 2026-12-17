package main

import (
	"bytes"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

// These tests run the dashboard's CAS script, for real, with /bin/sh against a
// temp directory, and play the other writer's part: another writer's lock
// (mkdir .<name>.lock + an "owner" marker it holds flock(2) on), a lock with no
// marker, a holder that is killed, and a writer that ignores the lock.

type casFixture struct {
	t          *testing.T
	dir, path  string
	lock       string
	shims      string
	base, next zoneAck
	baseBody   []byte
	nextBody   []byte
}

func newCASFixture(t *testing.T) *casFixture {
	t.Helper()
	for _, tool := range []string{"sh", "flock", "sha256sum", "awk", "sed", "cp", "mv"} {
		if _, err := exec.LookPath(tool); err != nil {
			t.Skipf("%s not available: %v", tool, err)
		}
	}
	dir := t.TempDir()
	f := &casFixture{t: t, dir: dir, path: filepath.Join(dir, "zones.json"), shims: t.TempDir()}
	f.lock = filepath.Join(dir, ".zones.json.lock")
	f.setBase([]byte(validTestZoneSpec))
	realCP, _ := exec.LookPath("cp")
	// cp: when INTRUDER names a file, a writer that ignores the lock replaces the
	// spec right after the script copied its backup (between its two checks).
	f.shim("cp", `"`+realCP+`" "$@"; [ -z "${INTRUDER:-}" ] || "`+realCP+`" "$INTRUDER" "$ZONE_PATH"`)
	// sync: the script's last step, still under its lock. With PAUSE set it waits
	// for $PAUSE/go, so a test can look at (or kill) a holder that has the lock.
	f.shim("sync", `[ -z "${PAUSE:-}" ] && exit 0; : >"$PAUSE/paused"; while [ ! -e "$PAUSE/go" ]; do sleep 0.02; done`)
	return f
}

func (f *casFixture) shim(name, body string) {
	f.t.Helper()
	if err := os.WriteFile(filepath.Join(f.shims, name), []byte("#!/bin/sh\n"+body+"\n"), 0o755); err != nil {
		f.t.Fatal(err)
	}
}

// setBase installs body as the spec and prepares the next revision from it.
func (f *casFixture) setBase(body []byte) {
	f.t.Helper()
	if err := os.WriteFile(f.path, body, 0o644); err != nil {
		f.t.Fatal(err)
	}
	f.baseBody = body
	f.base = mustAck(f.t, body)
	f.nextBody = bumpRevision(f.t, body)
	f.next = mustAck(f.t, f.nextBody)
}

func mustAck(t *testing.T, body []byte) zoneAck {
	t.Helper()
	ack, err := zoneAckForBytes(body)
	if err != nil {
		t.Fatal(err)
	}
	return ack
}

func bumpRevision(t *testing.T, body []byte) []byte {
	t.Helper()
	ack := mustAck(t, body)
	old := []byte(`"revision":` + strconv.Itoa(ack.Revision))
	if !bytes.Contains(body, old) {
		t.Fatalf("fixture has no %s", old)
	}
	return bytes.Replace(body, old, []byte(`"revision":`+strconv.Itoa(ack.Revision+1)), 1)
}

// command builds the script for the fixture's current base and next bytes.
func (f *casFixture) command(env ...string) *exec.Cmd {
	f.t.Helper()
	script, err := buildZoneSpecCASCommand(f.path, f.base, f.next)
	if err != nil {
		f.t.Fatal(err)
	}
	// ZONE_CAS_TEST_SHELL=bash runs the same tests under bash; the default is
	// /bin/sh, which is what the dashboard runs.
	shell := os.Getenv("ZONE_CAS_TEST_SHELL")
	if shell == "" {
		shell = "sh"
	}
	cmd := exec.Command(shell, "-c", script)
	cmd.Stdin = bytes.NewReader(f.nextBody)
	cmd.Env = append([]string{"PATH=" + f.shims + ":" + os.Getenv("PATH"), "ZONE_PATH=" + f.path}, env...)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	return cmd
}

func (f *casFixture) run(env ...string) (int, string) {
	f.t.Helper()
	cmd := f.command(env...)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	err := cmd.Run()
	var exitErr *exec.ExitError
	switch {
	case err == nil:
		return 0, stderr.String()
	case errors.As(err, &exitErr):
		return exitErr.ExitCode(), stderr.String()
	default:
		f.t.Fatal(err)
		return -1, ""
	}
}

func (f *casFixture) spec() []byte {
	f.t.Helper()
	body, err := os.ReadFile(f.path)
	if err != nil {
		f.t.Fatal(err)
	}
	return body
}

func (f *casFixture) lockExists() bool {
	_, err := os.Stat(f.lock)
	return err == nil
}

// foreignLock makes the lock directory as another writer would, with the given
// owner marker ("" for none). With hold, the returned file keeps an exclusive
// flock on the marker, as a live holder does; closing it is the holder dying.
func (f *casFixture) foreignLock(marker string, hold bool) *os.File {
	f.t.Helper()
	if err := os.Mkdir(f.lock, 0o755); err != nil {
		f.t.Fatal(err)
	}
	if marker == "" {
		return nil
	}
	owner := filepath.Join(f.lock, "owner")
	if err := os.WriteFile(owner, []byte(marker), 0o644); err != nil {
		f.t.Fatal(err)
	}
	if !hold {
		return nil
	}
	file, err := os.Open(owner)
	if err != nil {
		f.t.Fatal(err)
	}
	if err := syscall.Flock(int(file.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		f.t.Fatal(err)
	}
	f.t.Cleanup(func() { file.Close() })
	return file
}

func (f *casFixture) waitFor(path string) {
	f.t.Helper()
	deadline := time.Now().Add(20 * time.Second)
	for time.Now().Before(deadline) {
		if _, err := os.Stat(path); err == nil {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	f.t.Fatalf("timed out waiting for %s", path)
}

func TestZoneCASScriptInstallsAndCleansUp(t *testing.T) {
	f := newCASFixture(t)
	code, stderr := f.run()
	if code != 0 {
		t.Fatalf("exit %d: %s", code, stderr)
	}
	if !bytes.Equal(f.spec(), f.nextBody) {
		t.Fatal("the new spec is not installed")
	}
	if bak, _ := os.ReadFile(f.path + ".bak"); !bytes.Equal(bak, f.baseBody) {
		t.Fatal("the last-good backup is not the replaced file")
	}
	if f.lockExists() {
		t.Fatal("the lock was left behind")
	}
	if info, _ := os.Stat(f.path); info.Mode().Perm() != 0o644 {
		t.Fatalf("mode %v, want 0644", info.Mode().Perm())
	}
	leftovers, _ := filepath.Glob(filepath.Join(f.dir, "*.tmp.*"))
	if len(leftovers) != 0 {
		t.Fatalf("temp files left: %v", leftovers)
	}
}

func TestZoneCASScriptRefusals(t *testing.T) {
	cases := []struct {
		name     string
		arrange  func(*casFixture)
		wantCode int
		wantErr  string
		lockStay bool // a foreign lock must survive
	}{
		{
			name:     "stale base",
			arrange:  func(f *casFixture) { _ = os.WriteFile(f.path, bumpRevision(t, f.baseBody), 0o644) },
			wantCode: 73, wantErr: "ZONE_CAS_CONFLICT:stale",
		},
		{
			name:     "payload does not hash to expected",
			arrange:  func(f *casFixture) { f.nextBody = append(append([]byte(nil), f.nextBody...), ' ') },
			wantCode: 74, wantErr: "ZONE_CAS_PAYLOAD_MISMATCH",
		},
		{
			name:     "missing file",
			arrange:  func(f *casFixture) { _ = os.Remove(f.path) },
			wantCode: 73, wantErr: "ZONE_CAS_CONFLICT:missing",
		},
		{
			name:     "another writer's live lock",
			arrange:  func(f *casFixture) { f.foreignLock("other-writer flock 1\n", true) },
			wantCode: 73, wantErr: "ZONE_CAS_CONFLICT:locked", lockStay: true,
		},
		{
			name:     "a lock with no owner marker (an older script) is never broken",
			arrange:  func(f *casFixture) { f.foreignLock("", false) },
			wantCode: 73, wantErr: "ZONE_CAS_CONFLICT:locked", lockStay: true,
		},
		{
			name:     "a marker without flock is never broken",
			arrange:  func(f *casFixture) { f.foreignLock("other-writer 4242\n", false) },
			wantCode: 73, wantErr: "ZONE_CAS_CONFLICT:locked", lockStay: true,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			f := newCASFixture(t)
			tc.arrange(f)
			before, _ := os.ReadFile(f.path)
			code, stderr := f.run()
			if code != tc.wantCode || !strings.Contains(stderr, tc.wantErr) {
				t.Fatalf("exit %d stderr %q, want %d %q", code, stderr, tc.wantCode, tc.wantErr)
			}
			if after, _ := os.ReadFile(f.path); !bytes.Equal(after, before) {
				t.Fatal("a refused write changed the file")
			}
			if f.lockExists() != tc.lockStay {
				t.Fatalf("lock exists = %v, want %v", f.lockExists(), tc.lockStay)
			}
		})
	}
}

// TestZoneCASScriptBreaksADeadFlockLock: a holder that marked its lock "flock"
// and died (another writer or a dashboard script killed by SIGKILL)
// no longer holds the flock, so the next writer may take the lock.
func TestZoneCASScriptBreaksADeadFlockLock(t *testing.T) {
	for _, marker := range []string{"other-writer flock 77\n", "dashboard flock 4242 1764800000\n"} {
		t.Run(strings.Fields(marker)[0], func(t *testing.T) {
			f := newCASFixture(t)
			f.foreignLock(marker, false)
			code, stderr := f.run()
			if code != 0 || !strings.Contains(stderr, "ZONE_CAS_NOTICE:broke_dead_lock") {
				t.Fatalf("exit %d: %s", code, stderr)
			}
			if !bytes.Equal(f.spec(), f.nextBody) || f.lockExists() {
				t.Fatalf("installed=%v lock=%v", bytes.Equal(f.spec(), f.nextBody), f.lockExists())
			}
			if dead, _ := filepath.Glob(f.lock + ".dead*"); len(dead) != 0 {
				t.Fatalf("broken lock left behind: %v", dead)
			}
		})
	}
}

// TestZoneCASScriptHoldsAMarkedLiveLockAndSurvivesItsOwnDeath pauses a writer
// under its lock and checks what another writer sees: an owner marker saying
// "dashboard flock" whose flock is held (so it must not be broken), and a
// second writer turned away. Then the paused writer is killed with SIGKILL, as
// a container stop or an OOM kill would: the lock stays but is now dead,
// and the next writer breaks it and installs on top of the killed writer's file.
func TestZoneCASScriptHoldsAMarkedLiveLockAndSurvivesItsOwnDeath(t *testing.T) {
	f := newCASFixture(t)
	pause := t.TempDir()
	holder := f.command("PAUSE=" + pause)
	if err := holder.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = syscall.Kill(-holder.Process.Pid, syscall.SIGKILL); _ = holder.Wait() })
	f.waitFor(filepath.Join(pause, "paused"))

	marker, err := os.ReadFile(filepath.Join(f.lock, "owner"))
	if err != nil || !strings.HasPrefix(string(marker), "dashboard flock ") {
		t.Fatalf("owner marker %q err %v", marker, err)
	}
	owner, err := os.Open(filepath.Join(f.lock, "owner"))
	if err != nil {
		t.Fatal(err)
	}
	if err := syscall.Flock(int(owner.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); !errors.Is(err, syscall.EWOULDBLOCK) {
		t.Fatalf("flock on a live holder's marker = %v, want EWOULDBLOCK", err)
	}
	owner.Close()

	// A second writer from the same base, while the first holds the lock.
	second := newCASFixtureSharing(f)
	if code, stderr := second.run(); code != 73 || !strings.Contains(stderr, "ZONE_CAS_CONFLICT:locked") {
		t.Fatalf("second writer: exit %d %q", code, stderr)
	}

	// SIGKILL the holder and everything it started: no trap runs.
	if err := syscall.Kill(-holder.Process.Pid, syscall.SIGKILL); err != nil {
		t.Fatal(err)
	}
	_ = holder.Wait()
	if !f.lockExists() {
		t.Fatal("a SIGKILLed holder cannot have removed its lock")
	}
	// The killed writer had already renamed its file into place (sync is the last step).
	installed := f.spec()
	if !bytes.Equal(installed, f.nextBody) {
		t.Fatal("the killed writer's rename did not happen before its sync")
	}
	f.setBase(installed)
	code, stderr := f.run()
	if code != 0 || !strings.Contains(stderr, "broke_dead_lock") {
		t.Fatalf("next writer after the kill: exit %d %q", code, stderr)
	}
	if !bytes.Equal(f.spec(), f.nextBody) || f.lockExists() {
		t.Fatal("the next writer did not install or left the lock")
	}
}

// newCASFixtureSharing is a second writer on the same file and shims.
func newCASFixtureSharing(f *casFixture) *casFixture {
	g := *f
	return &g
}

// TestZoneCASScriptRechecksTheFileRightBeforeTheRename: something that ignores
// the lock replaces the spec after the script's first check. The check under
// the lock right before the rename must refuse, leaving the other write in place.
func TestZoneCASScriptRechecksTheFileRightBeforeTheRename(t *testing.T) {
	f := newCASFixture(t)
	intruder := bumpRevision(t, bumpRevision(t, f.baseBody))
	intruderPath := filepath.Join(t.TempDir(), "intruder.json")
	if err := os.WriteFile(intruderPath, intruder, 0o644); err != nil {
		t.Fatal(err)
	}
	code, stderr := f.run("INTRUDER=" + intruderPath)
	if code != 73 || !strings.Contains(stderr, "ZONE_CAS_CONFLICT:stale") {
		t.Fatalf("exit %d %q, want a stale conflict", code, stderr)
	}
	if !bytes.Equal(f.spec(), intruder) {
		t.Fatal("the script replaced a file that changed under it (lost update)")
	}
	if f.lockExists() {
		t.Fatal("the lock was left behind")
	}
}

// TestZoneCASScriptReleasesOnlyItsOwnLock: if the lock directory is no longer
// the script's own when it exits (here: it is replaced while the script is
// paused, which only a broken protocol could do), the exit trap leaves it alone
// and the script does not install.
func TestZoneCASScriptReleasesOnlyItsOwnLock(t *testing.T) {
	f := newCASFixture(t)
	// Pause inside cp (before the final checks) by making cp wait too.
	pause := t.TempDir()
	realCP, _ := exec.LookPath("cp")
	f.shim("cp", `"`+realCP+`" "$@"; [ -z "${PAUSE:-}" ] && exit 0; : >"$PAUSE/paused"; while [ ! -e "$PAUSE/go" ]; do sleep 0.02; done`)
	holder := f.command("PAUSE=" + pause)
	var stderr bytes.Buffer
	holder.Stderr = &stderr
	if err := holder.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = syscall.Kill(-holder.Process.Pid, syscall.SIGKILL) })
	f.waitFor(filepath.Join(pause, "paused"))
	// Swap the lock for someone else's.
	if err := os.Rename(f.lock, f.lock+".gone"); err != nil {
		t.Fatal(err)
	}
	f.foreignLock("other-writer flock 9\n", true)
	if err := os.WriteFile(filepath.Join(pause, "go"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	err := holder.Wait()
	var exitErr *exec.ExitError
	if !errors.As(err, &exitErr) || exitErr.ExitCode() != 73 || !strings.Contains(stderr.String(), "ZONE_CAS_CONFLICT:lost_lock") {
		t.Fatalf("err %v stderr %q, want a lost_lock conflict", err, stderr.String())
	}
	if !bytes.Equal(f.spec(), f.baseBody) {
		t.Fatal("a writer that lost its lock installed anyway")
	}
	if marker, _ := os.ReadFile(filepath.Join(f.lock, "owner")); string(marker) != "other-writer flock 9\n" {
		t.Fatalf("the exit trap touched another holder's lock: owner %q", marker)
	}
}
