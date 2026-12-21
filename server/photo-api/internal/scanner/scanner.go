package scanner

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"fmt"
	"image"
	_ "image/jpeg"
	_ "image/png"
	"io"
	"io/fs"
	"log/slog"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/rwcarlsen/goexif/exif"
	_ "golang.org/x/image/webp"

	"photo-api/internal/geo"
	"photo-api/internal/preview"
	"photo-api/internal/store"
)

var supportedImageExts = map[string]bool{
	".jpg":  true,
	".jpeg": true,
	".png":  true,
	".webp": true,
	".heic": true,
	".heif": true,
}

var supportedVideoExts = map[string]bool{
	".mp4":  true,
	".mov":  true,
	".m4v":  true,
	".webm": true,
}

const (
	ffprobeTimeout             = 15 * time.Second
	DefaultMinVideoSeconds     = 3.0
	DefaultLivePhotoMaxSeconds = 3.5
)

type Options struct {
	MinVideoSeconds     float64
	LivePhotoMaxSeconds float64
	DataDir             string
}

func DefaultOptions() Options {
	return Options{
		MinVideoSeconds:     DefaultMinVideoSeconds,
		LivePhotoMaxSeconds: DefaultLivePhotoMaxSeconds,
	}
}

var (
	reFilenameDate  = regexp.MustCompile(`(?:^|[^0-9])(19\d{2}|20\d{2})[-_]?([01]\d)[-_]?([0-3]\d)(?:[^0-9]|$)`)
	rePathYearMonth = regexp.MustCompile(`(?:^|/)(19\d{2}|20\d{2})[-/_]([01]\d)(?:/|$)`)
	rePathYearOnly  = regexp.MustCompile(`(?:^|/)(19\d{2}|20\d{2})(?:/|$)`)
	rePurelyNumeric = regexp.MustCompile(`^[0-9\-_.\s]+$`)
)

type Stats struct {
	Added            int   `json:"added"`
	Updated          int   `json:"updated"`
	Deleted          int   `json:"deleted"`
	Skipped          int   `json:"skipped"`
	Errors           int   `json:"errors"`
	PermissionDenied int   `json:"permissionDenied"`
	Corrupt          int   `json:"corrupt"`
	DurationMs       int64 `json:"durationMs"`
}

type probedVideoDuration struct {
	mtime       int64
	size        int64
	durationSec float64
}

type scanCandidate struct {
	fullPath  string
	relSlash  string
	dirSlash  string
	stemLower string
	mtime     int64
	size      int64
	modTime   time.Time
	isVid     bool
}

type Scanner struct {
	libraryDir          string
	geoNamesDir         string
	dataDir             string
	excludePatterns     []string
	minVideoSeconds     float64
	livePhotoMaxSeconds float64
	store               *store.Store
	cache               *preview.Cache

	mu     sync.Mutex
	probed map[string]probedVideoDuration

	unreadableMu        sync.Mutex
	unreadable          map[string]UnreadableEntry
	runtimeUnreadable   map[string]UnreadableEntry
	unreadableUpdatedAt time.Time
}

func New(libraryDir, geoNamesDir string, excludePatterns []string, st *store.Store, cache *preview.Cache, opts ...Options) *Scanner {
	resolved := DefaultOptions()
	if len(opts) > 0 {
		if opts[0].MinVideoSeconds >= 0 {
			resolved.MinVideoSeconds = opts[0].MinVideoSeconds
		}
		if opts[0].LivePhotoMaxSeconds >= 0 {
			resolved.LivePhotoMaxSeconds = opts[0].LivePhotoMaxSeconds
		}
		resolved.DataDir = opts[0].DataDir
	}
	return &Scanner{
		libraryDir:          libraryDir,
		geoNamesDir:         geoNamesDir,
		dataDir:             resolved.DataDir,
		excludePatterns:     excludePatterns,
		minVideoSeconds:     resolved.MinVideoSeconds,
		livePhotoMaxSeconds: resolved.LivePhotoMaxSeconds,
		store:               st,
		cache:               cache,
		probed:              make(map[string]probedVideoDuration),
		unreadable:          make(map[string]UnreadableEntry),
		runtimeUnreadable:   make(map[string]UnreadableEntry),
	}
}

func (s *Scanner) shouldExcludeVideo(durationSec float64, hasSiblingImage bool) bool {
	if durationSec < s.minVideoSeconds {
		return true
	}
	if hasSiblingImage && durationSec <= s.livePhotoMaxSeconds {
		return true
	}
	return false
}

func fileDirAndLowerStem(relSlash, baseName string) (string, string) {
	dir := filepath.ToSlash(filepath.Dir(relSlash))
	ext := filepath.Ext(baseName)
	stem := strings.ToLower(strings.TrimSuffix(baseName, ext))
	return dir, stem
}

func (s *Scanner) Scan(ctx context.Context) (Stats, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	start := time.Now()
	var stats Stats

	existing, err := s.store.ListPathMeta(ctx)
	if err != nil {
		return stats, fmt.Errorf("list existing assets: %w", err)
	}
	persistedProbes, _ := s.store.ListVideoProbes(ctx)
	persistedCorrupt, _ := s.store.ListCorruptFiles(ctx)

	s.unreadableMu.Lock()
	prevUnreadable := make(map[string]UnreadableEntry, len(s.unreadable))
	for k, v := range s.unreadable {
		prevUnreadable[k] = v
	}
	runtimeSnap := make(map[string]UnreadableEntry, len(s.runtimeUnreadable))
	for k, v := range s.runtimeUnreadable {
		runtimeSnap[k] = v
	}
	s.unreadableMu.Unlock()

	nextUnreadable := make(map[string]UnreadableEntry)
	recordUnreadable := func(entry UnreadableEntry) {
		stats.Errors++
		if entry.Reason == ReasonPermissionDenied {
			stats.PermissionDenied++
		} else {
			stats.Corrupt++
		}
		nextUnreadable[entry.RelPath] = entry
		old, existed := prevUnreadable[entry.RelPath]
		if !existed || old.Reason != entry.Reason || old.IsDir != entry.IsDir || old.hasStat != entry.hasStat || old.mtime != entry.mtime || old.size != entry.size {
			slog.Warn("unreadable library path skipped",
				"path", entry.RelPath,
				"reason", entry.Reason,
				"is_dir", entry.IsDir,
				"detail", entry.Detail,
			)
		}
	}

	seen := make(map[string]bool, len(existing))
	var geoResolver *geo.Resolver
	geoLoaded := false

	loadGeo := func() *geo.Resolver {
		if !geoLoaded {
			geoLoaded = true
			r, err := geo.LoadFromDir(s.geoNamesDir)
			if err != nil {
				slog.Warn("failed to load geonames", "dir", s.geoNamesDir, "error", err)
			} else if r != nil {
				geoResolver = r
			}
		}
		return geoResolver
	}

	var candidates []scanCandidate
	imageStems := make(map[string]map[string]bool)

	err = filepath.WalkDir(s.libraryDir, func(path string, d fs.DirEntry, walkErr error) error {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if walkErr != nil {
			if errors.Is(walkErr, fs.ErrNotExist) {
				return nil
			}
			baseName := filepath.Base(path)
			if path != s.libraryDir && shouldSkipDir(baseName, path, s.libraryDir, s.excludePatterns) {
				if d != nil && d.IsDir() {
					return filepath.SkipDir
				}
				return nil
			}
			relPath, relErr := filepath.Rel(s.libraryDir, path)
			relSlash := filepath.ToSlash(path)
			if relErr == nil {
				relSlash = filepath.ToSlash(relPath)
			}
			if matchesAnyExclude(relSlash, baseName, s.excludePatterns) {
				return nil
			}
			if errors.Is(walkErr, fs.ErrPermission) {
				isDir := d == nil || d.IsDir()
				recordUnreadable(UnreadableEntry{
					RelPath: relSlash,
					Reason:  ReasonPermissionDenied,
					Detail:  "permission denied",
					IsDir:   isDir,
				})
				if d != nil && d.IsDir() {
					return filepath.SkipDir
				}
				return nil
			}
			slog.Warn("walk error", "path", path, "error", walkErr)
			stats.Errors++
			return nil
		}

		name := d.Name()
		if d.IsDir() {
			if path == s.libraryDir {
				return nil
			}
			if shouldSkipDir(name, path, s.libraryDir, s.excludePatterns) {
				return filepath.SkipDir
			}
			return nil
		}

		if strings.HasPrefix(name, ".") {
			return nil
		}
		ext := strings.ToLower(filepath.Ext(name))
		isImg := supportedImageExts[ext]
		isVid := supportedVideoExts[ext]
		if !isImg && !isVid {
			return nil
		}

		relPath, err := filepath.Rel(s.libraryDir, path)
		if err != nil {
			stats.Errors++
			return nil
		}
		relSlash := filepath.ToSlash(relPath)
		if matchesAnyExclude(relSlash, name, s.excludePatterns) {
			return nil
		}

		info, err := d.Info()
		if err != nil {
			if errors.Is(err, fs.ErrNotExist) {
				return nil
			}
			if errors.Is(err, fs.ErrPermission) {
				recordUnreadable(UnreadableEntry{
					RelPath: relSlash,
					Reason:  ReasonPermissionDenied,
					Detail:  "permission denied",
				})
				return nil
			}
			stats.Errors++
			return nil
		}

		dirSlash, stemLower := fileDirAndLowerStem(relSlash, name)
		if isImg {
			stems := imageStems[dirSlash]
			if stems == nil {
				stems = make(map[string]bool)
				imageStems[dirSlash] = stems
			}
			stems[stemLower] = true
		}

		candidates = append(candidates, scanCandidate{
			fullPath:  path,
			relSlash:  relSlash,
			dirSlash:  dirSlash,
			stemLower: stemLower,
			mtime:     info.ModTime().Unix(),
			size:      info.Size(),
			modTime:   info.ModTime(),
			isVid:     isVid,
		})
		return nil
	})
	if err != nil {
		return stats, err
	}

	nextProbed := make(map[string]probedVideoDuration)
	var probesToPersist []store.VideoProbe
	var corruptToPersist []store.CorruptFile
	seenCandidates := make(map[string]scanCandidate, len(candidates))

	for _, c := range candidates {
		if ctx.Err() != nil {
			return stats, ctx.Err()
		}
		seenCandidates[c.relSlash] = c

		// Verify read permission in Go upfront so EACCES on photos or videos is caught in microseconds
		// without indexing unplayable assets or spawning failing ffprobe subprocesses.
		f, openErr := os.Open(c.fullPath)
		if openErr != nil {
			if errors.Is(openErr, fs.ErrNotExist) {
				continue
			}
			if preview.IsTransientResourceError(ctx.Err(), openErr, "") {
				slog.Warn("transient open failure during scan; preserving existing entry", "path", c.relSlash, "error", openErr)
				stats.Errors++
				if _, ok := existing[c.relSlash]; ok {
					seen[c.relSlash] = true
				}
				continue
			}
			reason := ReasonCorrupt
			detail := openErr.Error()
			if errors.Is(openErr, fs.ErrPermission) {
				reason = ReasonPermissionDenied
				detail = "permission denied"
			}
			recordUnreadable(UnreadableEntry{
				RelPath: c.relSlash,
				Reason:  reason,
				Detail:  detail,
				mtime:   c.mtime,
				size:    c.size,
				hasStat: true,
			})
			continue
		}
		_ = f.Close()

		// Skip and prune unchanged files already known to be corrupt from runtime decode, previous scan, or SQLite.
		if known, ok := runtimeSnap[c.relSlash]; ok && known.Reason == ReasonCorrupt && known.hasStat && known.mtime == c.mtime && known.size == c.size {
			recordUnreadable(known)
			continue
		}
		if known, ok := prevUnreadable[c.relSlash]; ok && known.Reason == ReasonCorrupt && known.hasStat && known.mtime == c.mtime && known.size == c.size {
			recordUnreadable(known)
			continue
		}
		if dbBad, ok := persistedCorrupt[c.relSlash]; ok && dbBad.Mtime == c.mtime && dbBad.Size == c.size {
			recordUnreadable(UnreadableEntry{
				RelPath: c.relSlash,
				Reason:  ReasonCorrupt,
				Detail:  dbBad.Detail,
				mtime:   c.mtime,
				size:    c.size,
				hasStat: true,
			})
			continue
		}

		prev, inExisting := existing[c.relSlash]
		var asset store.Asset

		if !c.isVid {
			seen[c.relSlash] = true
			if inExisting && prev.Mtime == c.mtime && prev.Size == c.size {
				stats.Skipped++
				continue
			}
			asset = buildAsset(c, loadGeo)
		} else {
			hasSiblingImage := imageStems[c.dirSlash][c.stemLower]
			if inExisting && prev.Mtime == c.mtime && prev.Size == c.size && prev.DurationSec > 0 {
				nextProbed[c.relSlash] = probedVideoDuration{
					mtime:       c.mtime,
					size:        c.size,
					durationSec: prev.DurationSec,
				}
				if s.shouldExcludeVideo(prev.DurationSec, hasSiblingImage) {
					// Persist excluded duration so restarts never need to re-ffprobe this clip.
					if dbProbe, ok := persistedProbes[c.relSlash]; !ok || dbProbe.Mtime != c.mtime || dbProbe.Size != c.size {
						probesToPersist = append(probesToPersist, store.VideoProbe{
							RelPath:     c.relSlash,
							Mtime:       c.mtime,
							Size:        c.size,
							DurationSec: prev.DurationSec,
						})
					}
					continue
				}
				seen[c.relSlash] = true
				stats.Skipped++
				continue
			}

			if !inExisting {
				if memo, ok := s.probed[c.relSlash]; ok && memo.mtime == c.mtime && memo.size == c.size {
					if s.shouldExcludeVideo(memo.durationSec, hasSiblingImage) {
						nextProbed[c.relSlash] = memo
						continue
					}
				}
				if dbProbe, ok := persistedProbes[c.relSlash]; ok && dbProbe.Mtime == c.mtime && dbProbe.Size == c.size {
					if s.shouldExcludeVideo(dbProbe.DurationSec, hasSiblingImage) {
						nextProbed[c.relSlash] = probedVideoDuration{
							mtime:       c.mtime,
							size:        c.size,
							durationSec: dbProbe.DurationSec,
						}
						continue
					}
				}
			}

			meta, probeErr := probeVideo(ctx, c.fullPath)
			if probeErr != nil {
				if preview.IsTransientResourceError(ctx.Err(), probeErr, "") {
					slog.Warn("transient ffprobe failure during scan; preserving existing entry", "path", c.relSlash, "error", probeErr)
					stats.Errors++
					if inExisting {
						seen[c.relSlash] = true
					}
					continue
				}
				recordUnreadable(UnreadableEntry{
					RelPath: c.relSlash,
					Reason:  ReasonCorrupt,
					Detail:  probeErr.Error(),
					mtime:   c.mtime,
					size:    c.size,
					hasStat: true,
				})
				corruptToPersist = append(corruptToPersist, store.CorruptFile{
					RelPath: c.relSlash,
					Mtime:   c.mtime,
					Size:    c.size,
					Detail:  probeErr.Error(),
				})
				continue
			}

			nextProbed[c.relSlash] = probedVideoDuration{
				mtime:       c.mtime,
				size:        c.size,
				durationSec: meta.durationSec,
			}
			probesToPersist = append(probesToPersist, store.VideoProbe{
				RelPath:     c.relSlash,
				Mtime:       c.mtime,
				Size:        c.size,
				DurationSec: meta.durationSec,
			})
			if s.shouldExcludeVideo(meta.durationSec, hasSiblingImage) {
				continue
			}

			seen[c.relSlash] = true
			asset = buildVideoAssetFromMeta(meta, c, loadGeo)
		}

		if err := s.store.UpsertAsset(ctx, asset); err != nil {
			slog.Warn("upsert asset failed", "path", c.relSlash, "error", err)
			stats.Errors++
			continue
		}
		if inExisting {
			stats.Updated++
			if s.cache != nil {
				s.cache.Evict(prev.ID)
			}
		} else {
			stats.Added++
		}
	}

	s.probed = nextProbed

	if len(probesToPersist) > 0 {
		_ = s.store.UpsertVideoProbes(ctx, probesToPersist)
	}
	var staleProbes []string
	for relPath := range persistedProbes {
		if _, ok := seenCandidates[relPath]; !ok {
			staleProbes = append(staleProbes, relPath)
		}
	}
	if len(staleProbes) > 0 {
		_ = s.store.DeleteVideoProbes(ctx, staleProbes)
	}

	for _, cf := range corruptToPersist {
		_ = s.store.UpsertCorruptFile(ctx, cf)
	}
	var staleCorrupt []string
	for relPath, dbBad := range persistedCorrupt {
		cand, exists := seenCandidates[relPath]
		if !exists || cand.mtime != dbBad.Mtime || cand.size != dbBad.Size {
			staleCorrupt = append(staleCorrupt, relPath)
		}
	}
	if len(staleCorrupt) > 0 {
		_ = s.store.DeleteCorruptFiles(ctx, staleCorrupt)
	}

	var toDelete []string
	for relPath, meta := range existing {
		if !seen[relPath] {
			toDelete = append(toDelete, relPath)
			if s.cache != nil {
				s.cache.Evict(meta.ID)
			}
		}
	}
	if len(toDelete) > 0 {
		if err := s.store.DeleteByRelPaths(ctx, toDelete); err != nil {
			return stats, fmt.Errorf("delete removed assets: %w", err)
		}
		stats.Deleted = len(toDelete)
	}

	// Release GeoNames in-memory index after scan so idle NAS RAM stays minimal.
	if geoResolver != nil {
		geoResolver = nil
		runtime.GC()
	}

	nowUTC := time.Now().UTC()
	s.unreadableMu.Lock()
	for rel, rtEntry := range s.runtimeUnreadable {
		if _, wasSnap := runtimeSnap[rel]; !wasSnap {
			// Concurrent runtime failure recorded while this Scan was in flight.
			nextUnreadable[rel] = rtEntry
			continue
		}
		if _, kept := nextUnreadable[rel]; !kept {
			delete(s.runtimeUnreadable, rel)
		}
	}
	s.unreadable = nextUnreadable
	s.unreadableUpdatedAt = nowUTC
	report := buildUnreadableReport(s.unreadable, s.unreadableUpdatedAt)
	dataDir := s.dataDir
	s.unreadableMu.Unlock()

	writeReportFiles(dataDir, report)

	stats.DurationMs = time.Since(start).Milliseconds()
	slog.Info("scan completed",
		"added", stats.Added,
		"updated", stats.Updated,
		"deleted", stats.Deleted,
		"skipped", stats.Skipped,
		"errors", stats.Errors,
		"permission_denied", stats.PermissionDenied,
		"corrupt", stats.Corrupt,
		"duration_ms", stats.DurationMs,
	)
	return stats, nil
}

func shouldSkipDir(name, fullPath, rootDir string, patterns []string) bool {
	if name == "@eaDir" || name == "#recycle" || strings.HasPrefix(name, ".") {
		return true
	}
	rel, err := filepath.Rel(rootDir, fullPath)
	if err != nil {
		return false
	}
	return matchesAnyExclude(filepath.ToSlash(rel), name, patterns)
}

func matchesAnyExclude(relSlash, baseName string, patterns []string) bool {
	for _, pat := range patterns {
		if ok, _ := filepath.Match(pat, baseName); ok {
			return true
		}
		if ok, _ := filepath.Match(pat, relSlash); ok {
			return true
		}
		if strings.Contains(relSlash, pat) && !strings.ContainsAny(pat, "*?[") {
			return true
		}
	}
	return false
}

// DeterministicUUID produces a stable UUID-formatted ID from a relative path.
func DeterministicUUID(relPath string) string {
	sum := sha256.Sum256([]byte(relPath))
	sum[6] = (sum[6] & 0x0f) | 0x50
	sum[8] = (sum[8] & 0x3f) | 0x80
	return fmt.Sprintf("%08x-%04x-%04x-%04x-%012x",
		sum[0:4], sum[4:6], sum[6:8], sum[8:10], sum[10:16])
}

func newBaseAsset(c scanCandidate, mediaType string) store.Asset {
	return store.Asset{
		ID:          DeterministicUUID(c.relSlash),
		RelPath:     c.relSlash,
		MediaType:   mediaType,
		Mtime:       c.mtime,
		Size:        c.size,
		Album:       deriveAlbum(c.relSlash),
		Orientation: 1,
		IndexedAt:   time.Now().UTC(),
	}
}

func applyGeoLocation(a *store.Asset, lat, lon float64, loadGeo func() *geo.Resolver) {
	if loadGeo == nil || (lat == 0 && lon == 0) {
		return
	}
	if r := loadGeo(); r != nil {
		if loc, ok := r.Lookup(lat, lon); ok {
			a.City = loc.City
			a.State = loc.State
			a.Country = loc.Country
		}
	}
}

func applyTakenDate(a *store.Asset, captureDate time.Time, relSlash string, modTime time.Time) {
	a.TakenAt = resolveDate(captureDate, relSlash, modTime)
	a.TakenYear = a.TakenAt.UTC().Year()
	a.TakenMonth = int(a.TakenAt.UTC().Month())
	a.TakenDay = a.TakenAt.UTC().Day()
}

func buildAsset(c scanCandidate, loadGeo func() *geo.Resolver) store.Asset {
	a := newBaseAsset(c, "IMAGE")

	if w, h := readImageDimensions(c.fullPath); w > 0 && h > 0 {
		a.Width = w
		a.Height = h
	}

	var exifDate time.Time
	if x := decodeEXIF(c.fullPath); x != nil {
		exifDate = extractEXIFDate(x)
		if tag, err := x.Get(exif.Orientation); err == nil {
			if v, err := tag.Int(0); err == nil && v >= 1 && v <= 8 {
				a.Orientation = v
			}
		}
		if lat, lon, err := x.LatLong(); err == nil {
			applyGeoLocation(&a, lat, lon, loadGeo)
		}
	}

	applyTakenDate(&a, exifDate, c.relSlash, c.modTime)
	return a
}

func readImageDimensions(path string) (int, int) {
	ext := strings.ToLower(filepath.Ext(path))
	if ext == ".heic" || ext == ".heif" {
		return 0, 0
	}
	f, err := os.Open(path)
	if err != nil {
		return 0, 0
	}
	defer f.Close()
	cfg, _, err := image.DecodeConfig(f)
	if err != nil {
		return 0, 0
	}
	return cfg.Width, cfg.Height
}

// decodeEXIF decodes EXIF from JPEG/TIFF directly, and for HEIC/HEIF locates
// the embedded "Exif\x00\x00" TIFF payload in the container header and wraps
// it in a minimal JPEG APP1 envelope for goexif.
func decodeEXIF(path string) *exif.Exif {
	ext := strings.ToLower(filepath.Ext(path))
	f, err := os.Open(path)
	if err != nil {
		return nil
	}
	defer f.Close()

	if ext == ".heic" || ext == ".heif" {
		if x := decodeHEICEXIF(f); x != nil {
			return x
		}
		if info, err := f.Stat(); err == nil && info.Size() > heicHeaderScanBytes {
			tailStart := info.Size() - heicTailScanBytes
			if tailStart < 0 {
				tailStart = 0
			}
			if _, err := f.Seek(tailStart, io.SeekStart); err == nil {
				return decodeHEICEXIF(f)
			}
		}
		return nil
	}
	x, err := exif.Decode(f)
	if err == nil && x != nil {
		return x
	}
	// Fallback for misnamed HEIC/HEIF containers saved with a .jpg/.jpeg extension.
	if _, seekErr := f.Seek(0, io.SeekStart); seekErr == nil {
		if hx := decodeHEICEXIF(f); hx != nil {
			return hx
		}
	}
	return nil
}

const (
	heicHeaderScanBytes = 2 * 1024 * 1024
	heicTailScanBytes   = 1 * 1024 * 1024
)

func hasTIFFMagic(b []byte) bool {
	if len(b) < 4 {
		return false
	}
	// Little-endian "II*\x00" or big-endian "MM\x00*"
	return (b[0] == 'I' && b[1] == 'I' && b[2] == 0x2a && b[3] == 0x00) ||
		(b[0] == 'M' && b[1] == 'M' && b[2] == 0x00 && b[3] == 0x2a)
}

func decodeHEICEXIF(r io.Reader) *exif.Exif {
	// Read header/metadata bytes where HEIC stores the Exif item.
	// Note: iPhone HEIC files also contain "Exif\x00\x00" inside the iinf/infe
	// item-info directory before the actual Exif TIFF payload, so scan all
	// occurrences and verify the following TIFF byte-order magic ("II*\x00" or "MM\x00*").
	data, err := io.ReadAll(io.LimitReader(r, heicHeaderScanBytes))
	if err != nil {
		return nil
	}
	marker := []byte("Exif\x00\x00")
	searchFrom := 0
	for searchFrom < len(data) {
		rel := bytes.Index(data[searchFrom:], marker)
		if rel < 0 {
			break
		}
		idx := searchFrom + rel
		searchFrom = idx + len(marker)

		tiffStart := idx + len(marker)
		if !hasTIFFMagic(data[tiffStart:]) {
			continue
		}

		payload := data[idx:]
		// Cap APP1 segment length to 65533 bytes (max JPEG APP1 payload)
		if len(payload) > 65533 {
			payload = payload[:65533]
		}
		var jpegBuf bytes.Buffer
		jpegBuf.Write([]byte{0xFF, 0xD8, 0xFF, 0xE1})
		_ = binary.Write(&jpegBuf, binary.BigEndian, uint16(len(payload)+2))
		jpegBuf.Write(payload)
		jpegBuf.Write([]byte{0xFF, 0xD9})

		if x, err := exif.Decode(&jpegBuf); err == nil && x != nil {
			return x
		}
	}
	return nil
}

// extractEXIFDate checks DateTimeOriginal -> DateTimeDigitized (CreateDate) -> DateTime.
func extractEXIFDate(x *exif.Exif) time.Time {
	for _, field := range []exif.FieldName{exif.DateTimeOriginal, exif.DateTimeDigitized, exif.DateTime} {
		tag, err := x.Get(field)
		if err != nil {
			continue
		}
		raw, err := tag.StringVal()
		if err != nil {
			continue
		}
		raw = strings.TrimSpace(strings.TrimRight(raw, "\x00"))
		if t, err := time.Parse("2006:01:02 15:04:05", raw); err == nil && !t.IsZero() {
			return t.UTC()
		}
	}
	return time.Time{}
}

// resolveDate enforces precedence: EXIF -> filename date -> folder path date -> file mtime.
func resolveDate(exifDate time.Time, relSlash string, modTime time.Time) time.Time {
	if !exifDate.IsZero() && exifDate.Year() >= 1970 {
		return exifDate.UTC()
	}
	base := filepath.Base(relSlash)
	if m := reFilenameDate.FindStringSubmatch(base); len(m) == 4 {
		if t, ok := parseYMD(m[1], m[2], m[3]); ok {
			return t
		}
	}
	dir := filepath.Dir(relSlash)
	if dir != "." {
		if m := rePathYearMonth.FindStringSubmatch(dir); len(m) == 3 {
			if t, ok := parseYMD(m[1], m[2], "01"); ok {
				return t
			}
		}
		if m := rePathYearOnly.FindStringSubmatch(dir); len(m) == 2 {
			if t, ok := parseYMD(m[1], "01", "01"); ok {
				return t
			}
		}
	}
	return modTime.UTC()
}

func parseYMD(yStr, mStr, dStr string) (time.Time, bool) {
	y, err1 := strconv.Atoi(yStr)
	m, err2 := strconv.Atoi(mStr)
	d, err3 := strconv.Atoi(dStr)
	if err1 != nil || err2 != nil || err3 != nil {
		return time.Time{}, false
	}
	if m < 1 || m > 12 || d < 1 || d > 31 {
		return time.Time{}, false
	}
	t := time.Date(y, time.Month(m), d, 12, 0, 0, 0, time.UTC)
	if int(t.Month()) != m || t.Day() != d {
		return time.Time{}, false
	}
	return t, true
}

// deriveAlbum returns the immediate parent directory name, omitted when at root
// or purely numeric (e.g. "2023", "07", "2023-07").
func deriveAlbum(relSlash string) string {
	dir := filepath.Dir(relSlash)
	if dir == "." || dir == "/" || dir == "" {
		return ""
	}
	parent := filepath.Base(dir)
	if parent == "." || parent == "/" || rePurelyNumeric.MatchString(parent) {
		return ""
	}
	return parent
}
