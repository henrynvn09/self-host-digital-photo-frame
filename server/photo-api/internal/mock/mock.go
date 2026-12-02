package mock

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"photo-api/internal/scanner"
	"photo-api/internal/store"
)

type spec struct {
	relPath     string
	mediaType   string
	durationSec float64
	yearsAgo    int
	daysOffset  int
	hourUTC     int
	minuteUTC   int
	city        string
	state       string
	country     string
	album       string
	width       int
	height      int
}

var demoSpecs = []spec{
	{
		relPath:     "Demo/Never_Gonna_Give_You_Up.mp4",
		mediaType:   "VIDEO",
		durationSec: 11.94,
		yearsAgo:    1,
		daysOffset:  0,
		hourUTC:     19,
		minuteUTC:   30,
		city:        "London",
		state:       "England",
		country:     "United Kingdom",
		album:       "80s Classics",
		width:       960,
		height:      720,
	},
	{
		relPath:     "Travel/Preikestolen_Fjord.jpg",
		mediaType:   "IMAGE",
		durationSec: 0,
		yearsAgo:    2,
		daysOffset:  -4,
		hourUTC:     14,
		minuteUTC:   15,
		city:        "Stavanger",
		state:       "Rogaland",
		country:     "Norway",
		album:       "Nordic Trip",
		width:       1600,
		height:      1067,
	},
	{
		relPath:     "Hiking/Himalayan_Basecamp.jpg",
		mediaType:   "IMAGE",
		durationSec: 0,
		yearsAgo:    3,
		daysOffset:  3,
		hourUTC:     8,
		minuteUTC:   45,
		city:        "Namche Bazaar",
		state:       "Koshi",
		country:     "Nepal",
		album:       "Mountain Trek",
		width:       1080,
		height:      1620,
	},
}

// BuildAssets returns the 3 demo assets (Rickroll 50fps video + 2 stock photos) in memory
// dated in distinct past years around `now` without touching any SQLite store.
func BuildAssets(mockDir string, now time.Time) ([]store.Asset, error) {
	anchor := now.UTC()
	out := make([]store.Asset, 0, len(demoSpecs))

	for _, item := range demoSpecs {
		fullPath := filepath.Join(mockDir, filepath.FromSlash(item.relPath))
		info, err := os.Stat(fullPath)
		if err != nil {
			return nil, fmt.Errorf("stat mock asset %s: %w", fullPath, err)
		}

		baseDate := anchor.AddDate(-item.yearsAgo, 0, item.daysOffset)
		taken := time.Date(
			baseDate.Year(),
			baseDate.Month(),
			baseDate.Day(),
			item.hourUTC,
			item.minuteUTC,
			0,
			0,
			time.UTC,
		)

		out = append(out, store.Asset{
			ID:          scanner.DeterministicUUID("demo:" + item.relPath),
			RelPath:     item.relPath,
			MediaType:   item.mediaType,
			DurationSec: item.durationSec,
			Mtime:       info.ModTime().Unix(),
			Size:        info.Size(),
			TakenAt:     taken,
			TakenYear:   taken.Year(),
			TakenMonth:  int(taken.Month()),
			TakenDay:    taken.Day(),
			City:        item.city,
			State:       item.state,
			Country:     item.country,
			Album:       item.album,
			Orientation: 1,
			Width:       item.width,
			Height:      item.height,
			IndexedAt:   anchor,
		})
	}

	return out, nil
}

// Seed populates an isolated SQLite store with the 3 demo assets (Rickroll 50fps video + 2 stock photos)
// dated in distinct past years around `now` so both `anniversary` and `random` modes return all 3 items cleanly.
func Seed(ctx context.Context, st *store.Store, mockDir string, now time.Time) ([]store.Asset, error) {
	assets, err := BuildAssets(mockDir, now)
	if err != nil {
		return nil, err
	}
	for _, asset := range assets {
		if err := st.UpsertAsset(ctx, asset); err != nil {
			return nil, fmt.Errorf("upsert mock asset %s: %w", asset.RelPath, err)
		}
	}
	return assets, nil
}
