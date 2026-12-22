package preview

import (
	"bufio"
	"os"
	"strconv"
	"strings"
)

// MemorySnapshot captures the container's effective cgroup memory limit and non-reclaimable usage.
type MemorySnapshot struct {
	LimitBytes int64
	UsedBytes  int64
	HasLimit   bool
}

const maxReasonableCgroupLimit = int64(1) << 56 // ignore kernel "unlimited" sentinels (~8 EiB)

func readCgroupMemory() MemorySnapshot {
	// 1. Try cgroup v2 (/sys/fs/cgroup/memory.max + memory.current + memory.stat)
	if limit, ok := parseCgroupIntFile("/sys/fs/cgroup/memory.max"); ok {
		if current, okCur := parseCgroupIntFile("/sys/fs/cgroup/memory.current"); okCur {
			reclaimable := parseCgroupStatKey("/sys/fs/cgroup/memory.stat", "inactive_file")
			used := current - reclaimable
			if used < 0 {
				used = 0
			}
			return MemorySnapshot{
				LimitBytes: limit,
				UsedBytes:  used,
				HasLimit:   true,
			}
		}
	}

	// 2. Fallback to cgroup v1 (Synology DSM Docker uses cgroup v1 memory hierarchy)
	if limit, ok := parseCgroupIntFile("/sys/fs/cgroup/memory/memory.limit_in_bytes"); ok {
		if current, okCur := parseCgroupIntFile("/sys/fs/cgroup/memory/memory.usage_in_bytes"); okCur {
			reclaimable := parseCgroupStatKey("/sys/fs/cgroup/memory/memory.stat", "total_inactive_file")
			if reclaimable == 0 {
				reclaimable = parseCgroupStatKey("/sys/fs/cgroup/memory/memory.stat", "inactive_file")
			}
			used := current - reclaimable
			if used < 0 {
				used = 0
			}
			return MemorySnapshot{
				LimitBytes: limit,
				UsedBytes:  used,
				HasLimit:   true,
			}
		}
	}

	return MemorySnapshot{}
}

func parseCgroupIntFile(path string) (int64, bool) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return 0, false
	}
	s := strings.TrimSpace(string(raw))
	if s == "" || s == "max" {
		return 0, false
	}
	v, err := strconv.ParseInt(s, 10, 64)
	if err != nil || v <= 0 || v >= maxReasonableCgroupLimit {
		return 0, false
	}
	return v, true
}

func parseCgroupStatKey(path, key string) int64 {
	f, err := os.Open(path)
	if err != nil {
		return 0
	}
	defer f.Close()

	sc := bufio.NewScanner(f)
	for sc.Scan() {
		fields := strings.Fields(sc.Text())
		if len(fields) == 2 && fields[0] == key {
			if v, err := strconv.ParseInt(fields[1], 10, 64); err == nil && v > 0 {
				return v
			}
			return 0
		}
	}
	return 0
}
