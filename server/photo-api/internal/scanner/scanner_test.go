package scanner

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/binary"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/rwcarlsen/goexif/exif"
	_ "modernc.org/sqlite"

	"photo-api/internal/store"
)

// buildMinimalBigEndianEXIF constructs a valid big-endian TIFF EXIF payload
// ("Exif\x00\x00MM\x00*...") containing Orientation=6 and DateTimeOriginal="2025:12:28 11:35:56".
func buildMinimalBigEndianEXIF() []byte {
	const dateStr = "2025:12:28 11:35:56\x00" // 20 bytes
	var buf bytes.Buffer
	buf.WriteString("Exif\x00\x00")

	// TIFF header (offset 0 inside TIFF): "MM", 0x002a, IFD0 offset = 8
	tiffStart := buf.Len()
	buf.Write([]byte{'M', 'M', 0x00, 0x2a})
	_ = binary.Write(&buf, binary.BigEndian, uint32(8))

	// IFD0 at TIFF offset 8: 2 entries (Orientation=0x0112, ExifIFDPointer=0x8769)
	_ = binary.Write(&buf, binary.BigEndian, uint16(2))
	// Entry 1: Orientation (0x0112), SHORT (3), count 1, value 6 left-aligned in 4 bytes
	_ = binary.Write(&buf, binary.BigEndian, uint16(0x0112))
	_ = binary.Write(&buf, binary.BigEndian, uint16(3))
	_ = binary.Write(&buf, binary.BigEndian, uint32(1))
	_ = binary.Write(&buf, binary.BigEndian, uint16(6))
	_ = binary.Write(&buf, binary.BigEndian, uint16(0))
	// Entry 2: ExifIFDPointer (0x8769), LONG (4), count 1, offset = 8 + 2 + 24 + 4 = 38
	_ = binary.Write(&buf, binary.BigEndian, uint16(0x8769))
	_ = binary.Write(&buf, binary.BigEndian, uint16(4))
	_ = binary.Write(&buf, binary.BigEndian, uint32(1))
	_ = binary.Write(&buf, binary.BigEndian, uint32(38))
	// Next IFD offset = 0
	_ = binary.Write(&buf, binary.BigEndian, uint32(0))

	// Exif SubIFD at TIFF offset 38: 1 entry (DateTimeOriginal=0x9003)
	_ = binary.Write(&buf, binary.BigEndian, uint16(1))
	// Entry 1: DateTimeOriginal (0x9003), ASCII (2), count 20, offset = 38 + 2 + 12 + 4 = 56
	_ = binary.Write(&buf, binary.BigEndian, uint16(0x9003))
	_ = binary.Write(&buf, binary.BigEndian, uint16(2))
	_ = binary.Write(&buf, binary.BigEndian, uint32(uint32(len(dateStr))))
	_ = binary.Write(&buf, binary.BigEndian, uint32(56))
	// Next IFD offset = 0
	_ = binary.Write(&buf, binary.BigEndian, uint32(0))

	if got := buf.Len() - tiffStart; got != 56 {
		panic("unexpected TIFF offset")
	}
	buf.WriteString(dateStr)
	return buf.Bytes()
}

func TestDecodeHEICEXIF_SkipsInfeBoxFalsePositive(t *testing.T) {
	var fakeHEIC bytes.Buffer
	fakeHEIC.Write(make([]byte, 512))
	// Mimic iPhone HEIC iinf/infe item-info box containing "Exif\x00\x00" NOT followed by TIFF magic
	fakeHEIC.Write([]byte("Exif\x00\x00\x00\x00)infe\x02\x00\x00"))
	fakeHEIC.Write(make([]byte, 4096))
	fakeHEIC.Write(buildMinimalBigEndianEXIF())

	x := decodeHEICEXIF(&fakeHEIC)
	if x == nil {
		t.Fatalf("expected decodeHEICEXIF to skip infe box and parse real TIFF EXIF, got nil")
	}

	gotDate := extractEXIFDate(x)
	wantDate := time.Date(2025, 12, 28, 11, 35, 56, 0, time.UTC)
	if !gotDate.Equal(wantDate) {
		t.Fatalf("DateTimeOriginal = %v, want %v", gotDate, wantDate)
	}

	orientTag, err := x.Get(exif.Orientation)
	if err != nil {
		t.Fatalf("Orientation tag missing: %v", err)
	}
	orient, err := orientTag.Int(0)
	if err != nil || orient != 6 {
		t.Fatalf("Orientation = %d (err=%v), want 6", orient, err)
	}
}

func TestHEICReindexMigrationUpdatesExistingRows(t *testing.T) {
	ctx := context.Background()
	tmp := t.TempDir()
	libDir := filepath.Join(tmp, "photos")
	dataDir := filepath.Join(tmp, "data")
	if err := os.MkdirAll(libDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(dataDir, 0o755); err != nil {
		t.Fatal(err)
	}

	heicPath := filepath.Join(libDir, "IMG_1747.HEIC")
	var content bytes.Buffer
	content.Write([]byte("Exif\x00\x00\x00\x00)infe\x02\x00\x00"))
	content.Write(make([]byte, 1024))
	content.Write(buildMinimalBigEndianEXIF())
	if err := os.WriteFile(heicPath, content.Bytes(), 0o644); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(heicPath)
	if err != nil {
		t.Fatal(err)
	}

	// 1. Seed a database row matching file mtime/size, then reset PRAGMA user_version = 0
	// to simulate an existing pre-fix NAS database.
	stInit, err := store.Open(dataDir)
	if err != nil {
		t.Fatal(err)
	}
	staleAsset := store.Asset{
		ID:          DeterministicUUID("IMG_1747.HEIC"),
		RelPath:     "IMG_1747.HEIC",
		MediaType:   "IMAGE",
		Mtime:       info.ModTime().Unix(),
		Size:        info.Size(),
		TakenAt:     time.Date(2026, 10, 31, 12, 0, 0, 0, time.UTC),
		TakenYear:   2026,
		TakenMonth:  10,
		TakenDay:    31,
		Orientation: 1,
		IndexedAt:   time.Now().UTC(),
	}
	if err := stInit.UpsertAsset(ctx, staleAsset); err != nil {
		t.Fatal(err)
	}
	_ = stInit.Close()

	rawDB, err := sql.Open("sqlite", filepath.Join(dataDir, "index.db"))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := rawDB.Exec(`PRAGMA user_version = 0`); err != nil {
		t.Fatal(err)
	}
	_ = rawDB.Close()

	// 2. Reopen store (triggers user_version 0 -> 1 migration invalidating .HEIC mtime) and scan.
	st, err := store.Open(dataDir)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	sc := New(libDir, "", nil, st, nil)
	stats, err := sc.Scan(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if stats.Updated != 1 {
		t.Fatalf("stats.Updated = %d, want 1 (existing HEIC row re-indexed)", stats.Updated)
	}

	got, err := st.GetAsset(ctx, DeterministicUUID("IMG_1747.HEIC"))
	if err != nil || got == nil {
		t.Fatalf("GetAsset failed: %v", err)
	}
	wantDate := time.Date(2025, 12, 28, 11, 35, 56, 0, time.UTC)
	if !got.TakenAt.Equal(wantDate) || got.Orientation != 6 {
		t.Fatalf("got TakenAt=%v Orientation=%d, want %v and 6", got.TakenAt, got.Orientation, wantDate)
	}
}

func TestRealHEICFileIfProvided(t *testing.T) {
	p := os.Getenv("REAL_HEIC")
	if p == "" {
		t.Skip("REAL_HEIC not set")
	}
	x := decodeEXIF(p)
	if x == nil {
		t.Fatalf("decodeEXIF(%s) returned nil", p)
	}
	lat, lon, err := x.LatLong()
	if err != nil {
		t.Fatalf("LatLong failed: %v", err)
	}
	dt := extractEXIFDate(x)
	t.Logf("Parsed real HEIC: lat=%.6f lon=%.6f date=%s", lat, lon, dt.Format(time.RFC3339))
}

func TestPermissionDeniedAndRuntimeCorruptTracking(t *testing.T) {
	if os.Getuid() == 0 {
		t.Skip("skipping chmod 000 permission test when running as root")
	}
	ctx := context.Background()
	tmp := t.TempDir()
	libDir := filepath.Join(tmp, "photos")
	dataDir := filepath.Join(tmp, "data")
	if err := os.MkdirAll(filepath.Join(libDir, "Family"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(libDir, "LockedAlbum"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(dataDir, 0o755); err != nil {
		t.Fatal(err)
	}

	okRel := "Family/ok_20250101.jpg"
	lockedPhotoRel := "Family/locked_20250102.jpg"
	lockedVidRel := "Family/locked_20250103.mov"
	runtimeCorruptRel := "Family/truncated_20250104.jpg"

	for _, rel := range []string{okRel, lockedPhotoRel, lockedVidRel, runtimeCorruptRel} {
		if err := os.WriteFile(filepath.Join(libDir, filepath.FromSlash(rel)), []byte("stub-bytes"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(libDir, "LockedAlbum", "inside.jpg"), []byte("secret"), 0o644); err != nil {
		t.Fatal(err)
	}

	lockedPhotoFull := filepath.Join(libDir, filepath.FromSlash(lockedPhotoRel))
	lockedVidFull := filepath.Join(libDir, filepath.FromSlash(lockedVidRel))
	lockedDirFull := filepath.Join(libDir, "LockedAlbum")
	if err := os.Chmod(lockedPhotoFull, 0o000); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(lockedVidFull, 0o000); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(lockedDirFull, 0o000); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_ = os.Chmod(lockedPhotoFull, 0o644)
		_ = os.Chmod(lockedVidFull, 0o644)
		_ = os.Chmod(lockedDirFull, 0o755)
	})

	st, err := store.Open(dataDir)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	sc := New(libDir, "", nil, st, nil, Options{DataDir: dataDir})

	// 1. Initial scan indexes only readable photos and records 3 permission-denied items (2 files + 1 dir).
	stats1, err := sc.Scan(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if stats1.Added != 2 || stats1.PermissionDenied != 3 || stats1.Errors != 3 {
		t.Fatalf("scan1 stats = %+v, want Added=2 PermissionDenied=3 Errors=3", stats1)
	}
	if got, _ := st.GetAsset(ctx, DeterministicUUID(lockedPhotoRel)); got != nil {
		t.Fatalf("expected locked photo %s to be excluded from SQLite index", lockedPhotoRel)
	}

	permTxt, err := os.ReadFile(filepath.Join(dataDir, PermissionDeniedReportFile))
	if err != nil {
		t.Fatalf("read permission-denied.txt: %v", err)
	}
	for _, wantSub := range []string{"# Total: 3", lockedPhotoRel, lockedVidRel, "LockedAlbum/"} {
		if !strings.Contains(string(permTxt), wantSub) {
			t.Fatalf("permission-denied.txt missing %q:\n%s", wantSub, string(permTxt))
		}
	}

	// 2. Runtime decode discovers truncated_20250104.jpg is corrupt -> writes corrupt-media.txt immediately
	// and prunes it from SQLite on the next scan while unchanged.
	corruptFull := filepath.Join(libDir, filepath.FromSlash(runtimeCorruptRel))
	sc.RecordRuntimeFailure(runtimeCorruptRel, corruptFull, errors.New("media asset unreadable or corrupt: unexpected EOF"))

	corruptTxt, err := os.ReadFile(filepath.Join(dataDir, CorruptMediaReportFile))
	if err != nil {
		t.Fatalf("read corrupt-media.txt: %v", err)
	}
	if !strings.Contains(string(corruptTxt), runtimeCorruptRel) {
		t.Fatalf("corrupt-media.txt missing %q:\n%s", runtimeCorruptRel, string(corruptTxt))
	}

	// Also revoke read permission on ok_20250101.jpg to verify previously indexed assets get pruned.
	okFull := filepath.Join(libDir, filepath.FromSlash(okRel))
	if err := os.Chmod(okFull, 0o000); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(okFull, 0o644) })

	stats2, err := sc.Scan(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if stats2.Deleted != 2 || stats2.PermissionDenied != 4 || stats2.Corrupt != 1 {
		t.Fatalf("scan2 stats = %+v, want Deleted=2 PermissionDenied=4 Corrupt=1", stats2)
	}
	if got, _ := st.GetAsset(ctx, DeterministicUUID(runtimeCorruptRel)); got != nil {
		t.Fatalf("expected runtime-corrupt asset to be pruned on next scan")
	}
	if got, _ := st.GetAsset(ctx, DeterministicUUID(okRel)); got != nil {
		t.Fatalf("expected newly permission-denied asset to be pruned on next scan")
	}

	// 3. Remediating permissions restores assets with the same deterministic UUID and clears permission-denied.txt.
	for _, p := range []string{okFull, lockedPhotoFull} {
		if err := os.Chmod(p, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Chmod(lockedDirFull, 0o755); err != nil {
		t.Fatal(err)
	}
	_ = os.Remove(lockedVidFull) // remove stub .mov so only real/valid photos remain

	// Also test runtime permission error classification via fs.ErrPermission
	sc.RecordRuntimeFailure("Family/temp.jpg", lockedVidFull, fs.ErrNotExist)

	stats3, err := sc.Scan(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if stats3.Added != 3 || stats3.PermissionDenied != 0 || stats3.Corrupt != 1 {
		t.Fatalf("scan3 stats = %+v, want Added=3 PermissionDenied=0 Corrupt=1", stats3)
	}
	permTxtAfter, err := os.ReadFile(filepath.Join(dataDir, PermissionDeniedReportFile))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(permTxtAfter), "# Total: 0") {
		t.Fatalf("expected permission-denied.txt to clear to Total: 0, got:\n%s", string(permTxtAfter))
	}

	// 4. Transient OOM / SIGKILL errors must NOT mark healthy files as corrupt,
	// while genuinely corrupt files & excluded video probes persist across Scanner restarts in SQLite.
	sc.RecordRuntimeFailure(okRel, okFull, errors.New("read /photos/Family/ok_20250101.jpg: cannot allocate memory"))
	sc.RecordRuntimeFailure(okRel, okFull, errors.New("ffmpeg transcode /photos/Family/vid.mp4: signal: killed"))
	if rep := sc.UnreadableReport(); rep.CorruptCount != 1 {
		t.Fatalf("expected transient OOM/SIGKILL errors not to add corrupt entries, got CorruptCount=%d (%+v)", rep.CorruptCount, rep.Corrupt)
	}

	if err := st.UpsertVideoProbes(ctx, []store.VideoProbe{{
		RelPath:     "Family/live_20250101.mov",
		Mtime:       1700000000,
		Size:        4096,
		DurationSec: 2.1,
	}}); err != nil {
		t.Fatalf("UpsertVideoProbes: %v", err)
	}
	probes, err := st.ListVideoProbes(ctx)
	if err != nil || probes["Family/live_20250101.mov"].DurationSec != 2.1 {
		t.Fatalf("expected persisted video probe 2.1s, got err=%v probes=%+v", err, probes)
	}

	// Fresh Scanner (simulating container restart) still remembers runtimeCorruptRel from SQLite without re-adding it!
	scRestarted := New(libDir, "", nil, st, nil, Options{DataDir: dataDir})
	stats4, err := scRestarted.Scan(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if stats4.Added != 0 || stats4.Corrupt != 1 {
		t.Fatalf("restarted scan stats = %+v, want Added=0 Corrupt=1 (persisted in SQLite)", stats4)
	}
}
