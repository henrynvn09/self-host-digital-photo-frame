package scanner

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"photo-api/internal/preview"
	"photo-api/internal/store"
)

const (
	ReasonPermissionDenied = "permission_denied"
	ReasonCorrupt          = "corrupt"

	PermissionDeniedReportFile = "permission-denied.txt"
	CorruptMediaReportFile     = "corrupt-media.txt"
)

type UnreadableEntry struct {
	RelPath string `json:"path"`
	Reason  string `json:"reason"`
	Detail  string `json:"detail"`
	IsDir   bool   `json:"isDir,omitempty"`

	mtime   int64
	size    int64
	hasStat bool
}

type FolderCount struct {
	Folder string `json:"folder"`
	Count  int    `json:"count"`
}

type UnreadableReport struct {
	UpdatedAt               string            `json:"updatedAt"`
	PermissionDeniedCount   int               `json:"permissionDeniedCount"`
	CorruptCount            int               `json:"corruptCount"`
	PermissionDeniedFolders []FolderCount     `json:"permissionDeniedFolders"`
	CorruptFolders          []FolderCount     `json:"corruptFolders"`
	PermissionDenied        []UnreadableEntry `json:"permissionDenied"`
	Corrupt                 []UnreadableEntry `json:"corrupt"`
}

func cleanErrorDetail(err error) string {
	if err == nil {
		return ""
	}
	msg := strings.TrimSpace(err.Error())
	msg = strings.TrimPrefix(msg, "media asset unreadable or corrupt: ")
	return msg
}

func entryGroupFolder(e UnreadableEntry) string {
	if e.IsDir {
		if e.RelPath == "" || e.RelPath == "." {
			return "."
		}
		return e.RelPath
	}
	dir := filepath.ToSlash(filepath.Dir(e.RelPath))
	if dir == "" || dir == "." || dir == "/" {
		return "."
	}
	return dir
}

func summarizeFolders(entries []UnreadableEntry) []FolderCount {
	if len(entries) == 0 {
		return []FolderCount{}
	}
	counts := make(map[string]int)
	for _, e := range entries {
		counts[entryGroupFolder(e)]++
	}
	out := make([]FolderCount, 0, len(counts))
	for folder, count := range counts {
		out = append(out, FolderCount{Folder: folder, Count: count})
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Count != out[j].Count {
			return out[i].Count > out[j].Count
		}
		return out[i].Folder < out[j].Folder
	})
	return out
}

func buildUnreadableReport(items map[string]UnreadableEntry, updatedAt time.Time) UnreadableReport {
	perm := make([]UnreadableEntry, 0)
	corrupt := make([]UnreadableEntry, 0)
	for _, e := range items {
		switch e.Reason {
		case ReasonPermissionDenied:
			perm = append(perm, e)
		default:
			corrupt = append(corrupt, e)
		}
	}
	sort.Slice(perm, func(i, j int) bool { return perm[i].RelPath < perm[j].RelPath })
	sort.Slice(corrupt, func(i, j int) bool { return corrupt[i].RelPath < corrupt[j].RelPath })

	ts := ""
	if !updatedAt.IsZero() {
		ts = updatedAt.UTC().Format(time.RFC3339)
	}
	return UnreadableReport{
		UpdatedAt:               ts,
		PermissionDeniedCount:   len(perm),
		CorruptCount:            len(corrupt),
		PermissionDeniedFolders: summarizeFolders(perm),
		CorruptFolders:          summarizeFolders(corrupt),
		PermissionDenied:        perm,
		Corrupt:                 corrupt,
	}
}

// UnreadableReport returns a thread-safe snapshot of currently tracked permission-blocked and corrupt paths.
func (s *Scanner) UnreadableReport() UnreadableReport {
	s.unreadableMu.Lock()
	defer s.unreadableMu.Unlock()
	return buildUnreadableReport(s.unreadable, s.unreadableUpdatedAt)
}

// RecordRuntimeFailure records an unreadable or corrupt media error discovered during preview/stream generation,
// updates the report files in DataDir immediately, and feeds subsequent Scans so unchanged broken assets get pruned.
func (s *Scanner) RecordRuntimeFailure(relPath, fullPath string, err error) {
	if s == nil || relPath == "" || fullPath == "" || err == nil {
		return
	}
	// Never classify transient memory exhaustion, cgroup OOM kills, or canceled contexts as corrupt media.
	if preview.IsTransientResourceError(nil, err, "") {
		return
	}
	relSlash := filepath.ToSlash(relPath)

	info, statErr := os.Stat(fullPath)
	reason := ReasonCorrupt
	switch {
	case errors.Is(err, fs.ErrPermission) || (statErr != nil && errors.Is(statErr, fs.ErrPermission)):
		reason = ReasonPermissionDenied
	case statErr != nil && errors.Is(statErr, fs.ErrNotExist):
		// Deleted between scans; next Scan will prune it normally.
		return
	}

	entry := UnreadableEntry{
		RelPath: relSlash,
		Reason:  reason,
		Detail:  cleanErrorDetail(err),
	}
	if statErr == nil && info != nil {
		entry.mtime = info.ModTime().Unix()
		entry.size = info.Size()
		entry.hasStat = true
	}

	if reason == ReasonCorrupt && entry.hasStat && s.store != nil {
		_ = s.store.UpsertCorruptFile(context.Background(), store.CorruptFile{
			RelPath: relSlash,
			Mtime:   entry.mtime,
			Size:    entry.size,
			Detail:  entry.Detail,
		})
	}

	s.unreadableMu.Lock()
	s.runtimeUnreadable[relSlash] = entry
	if prev, ok := s.unreadable[relSlash]; ok && prev == entry {
		s.unreadableMu.Unlock()
		return
	}
	s.unreadable[relSlash] = entry
	s.unreadableUpdatedAt = time.Now().UTC()
	report := buildUnreadableReport(s.unreadable, s.unreadableUpdatedAt)
	dataDir := s.dataDir
	s.unreadableMu.Unlock()

	writeReportFiles(dataDir, report)
}

func writeReportFiles(dataDir string, report UnreadableReport) {
	if dataDir == "" {
		return
	}
	_ = writeTextReportAtomic(
		filepath.Join(dataDir, PermissionDeniedReportFile),
		"photo-api permission-denied report",
		"Fix via DSM Task Scheduler (root): bash /volume1/docker/photoframe/fix-photo-permissions.sh",
		"All library paths are readable.",
		report.UpdatedAt,
		report.PermissionDenied,
		report.PermissionDeniedFolders,
		false,
	)
	_ = writeTextReportAtomic(
		filepath.Join(dataDir, CorruptMediaReportFile),
		"photo-api corrupt/unsupported media report",
		"Replace or remove damaged files below; fixed files re-index automatically on the next scan.",
		"No corrupt or unsupported media files detected.",
		report.UpdatedAt,
		report.Corrupt,
		report.CorruptFolders,
		true,
	)
}

func writeTextReportAtomic(
	targetPath string,
	title string,
	hint string,
	emptyNote string,
	updatedAt string,
	entries []UnreadableEntry,
	folders []FolderCount,
	includeDetailComment bool,
) error {
	var buf bytes.Buffer
	fmt.Fprintf(&buf, "# %s\n", title)
	if updatedAt != "" {
		fmt.Fprintf(&buf, "# Updated: %s\n", updatedAt)
	}
	fmt.Fprintf(&buf, "# Total: %d\n", len(entries))
	if len(entries) == 0 {
		fmt.Fprintf(&buf, "# %s\n", emptyNote)
	} else {
		if len(folders) > 0 {
			buf.WriteString("# Folders:\n")
			for _, f := range folders {
				fmt.Fprintf(&buf, "#   %5d  %s\n", f.Count, f.Folder)
			}
		}
		if hint != "" {
			fmt.Fprintf(&buf, "#\n# %s\n", hint)
		}
		buf.WriteString("# Paths (relative to PHOTOS_PATH):\n")
		for _, e := range entries {
			if includeDetailComment && e.Detail != "" {
				oneLine := strings.Join(strings.Fields(e.Detail), " ")
				fmt.Fprintf(&buf, "#   error: %s\n", oneLine)
			}
			line := e.RelPath
			if e.IsDir && !strings.HasSuffix(line, "/") {
				line += "/"
			}
			buf.WriteString(line)
			buf.WriteByte('\n')
		}
	}

	if err := os.MkdirAll(filepath.Dir(targetPath), 0o755); err != nil {
		return err
	}
	tmpPath := fmt.Sprintf("%s.%d.tmp", targetPath, time.Now().UnixNano())
	if err := os.WriteFile(tmpPath, buf.Bytes(), 0o644); err != nil {
		return err
	}
	return os.Rename(tmpPath, targetPath)
}
