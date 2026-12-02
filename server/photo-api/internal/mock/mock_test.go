package mock_test

import (
	"bytes"
	"context"
	"encoding/json"
	"image/jpeg"
	"io"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
	"time"

	"photo-api/internal/api"
	"photo-api/internal/mock"
	"photo-api/internal/preview"
	"photo-api/internal/store"
)

func TestMockSeedAnd50FPSRickrollStream(t *testing.T) {
	mockDir, err := filepath.Abs("../../mock-media")
	if err != nil {
		t.Fatalf("resolve mock-media dir: %v", err)
	}

	tmpData := t.TempDir()
	st, err := store.Open(tmpData)
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer st.Close()

	cache, err := preview.NewCache(tmpData, preview.Options{
		Mode:           "memory",
		MaxWidth:       1600,
		MaxHeight:      1600,
		JPEGQuality:    88,
		MaxMB:          512,
		FrameWidth:     900,
		FrameHeight:    1600,
		VideoMaxWidth:  1920,
		VideoMaxHeight: 1080,
		VideoFPS:       50,
	})
	if err != nil {
		t.Fatalf("new cache: %v", err)
	}

	now := time.Date(2026, 12, 2, 20, 0, 0, 0, time.UTC)
	demoAssets, err := mock.BuildAssets(mockDir, now)
	if err != nil {
		t.Fatalf("mock.BuildAssets failed: %v", err)
	}
	if len(demoAssets) != 3 {
		t.Fatalf("expected 3 mock assets, got %d", len(demoAssets))
	}

	// Seed a simulated private photo into the real SQLite store to verify ?demo=1 never leaks real photos
	if err := st.UpsertAsset(context.Background(), store.Asset{
		ID:          "private-family-photo",
		RelPath:     "Family/Private.jpg",
		MediaType:   "IMAGE",
		Mtime:       now.Unix(),
		Size:        1234,
		TakenAt:     now,
		TakenYear:   2026,
		TakenMonth:  12,
		TakenDay:    2,
		Orientation: 1,
		IndexedAt:   now,
	}); err != nil {
		t.Fatalf("seed private photo: %v", err)
	}

	srv := api.NewServer(tmpData, "demo-key", st, nil, cache)
	srv.SetDemoAssets(mockDir, demoAssets)
	seeded := demoAssets
	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	// 1a. Normal /api/search/random returns ONLY the real library photo (not demo assets)
	normalReq, _ := http.NewRequest("POST", ts.URL+"/api/search/random", bytes.NewBufferString(`{"size":100}`))
	normalReq.Header.Set("x-api-key", "demo-key")
	normalReq.Header.Set("Content-Type", "application/json")
	normalResp, err := ts.Client().Do(normalReq)
	if err != nil {
		t.Fatalf("POST normal /api/search/random: %v", err)
	}
	var normalItems []map[string]any
	_ = json.NewDecoder(normalResp.Body).Decode(&normalItems)
	_ = normalResp.Body.Close()
	if len(normalItems) != 1 || normalItems[0]["id"] != "private-family-photo" {
		t.Fatalf("expected only real photo on normal search, got %+v", normalItems)
	}

	// 1b. Demo /api/search/random?demo=1 returns ONLY the 3 demo items (zero real photos!)
	req, _ := http.NewRequest("POST", ts.URL+"/api/search/random?demo=1", bytes.NewBufferString(`{"size":100}`))
	req.Header.Set("x-api-key", "demo-key")
	req.Header.Set("Content-Type", "application/json")
	resp, err := ts.Client().Do(req)
	if err != nil {
		t.Fatalf("POST /api/search/random: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on random search, got %d", resp.StatusCode)
	}
	var items []map[string]any
	if err := json.NewDecoder(resp.Body).Decode(&items); err != nil {
		t.Fatalf("decode random search: %v", err)
	}
	if len(items) != 3 {
		t.Fatalf("expected 3 items from random search, got %d", len(items))
	}

	// 2. Verify Rickroll warm reports 50 fps and 1s stream emits ~50 frames of 960x720 JPEG
	rickID := seeded[0].ID
	warmReq, _ := http.NewRequest("POST", ts.URL+"/api/assets/"+rickID+"/warm?window=1.0&fps=50", nil)
	warmReq.Header.Set("x-api-key", "demo-key")
	warmResp, err := ts.Client().Do(warmReq)
	if err != nil {
		t.Fatalf("POST /warm: %v", err)
	}
	defer warmResp.Body.Close()
	if warmResp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(warmResp.Body)
		t.Fatalf("expected 200 on Rickroll /warm, got %d: %s", warmResp.StatusCode, string(body))
	}
	var warmBody map[string]any
	if err := json.NewDecoder(warmResp.Body).Decode(&warmBody); err != nil {
		t.Fatalf("decode warm json: %v", err)
	}
	if fpsVal, _ := warmBody["fps"].(float64); fpsVal < 49.5 || fpsVal > 50.5 {
		t.Fatalf("expected 50 fps on Rickroll warm, got %v (%+v)", warmBody["fps"], warmBody)
	}

	streamReq, _ := http.NewRequest("GET", ts.URL+"/api/assets/"+rickID+"/stream?window=1.0&fps=50", nil)
	streamReq.Header.Set("x-api-key", "demo-key")
	streamResp, err := ts.Client().Do(streamReq)
	if err != nil {
		t.Fatalf("GET /stream: %v", err)
	}
	defer streamResp.Body.Close()
	if streamResp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on Rickroll /stream, got %d", streamResp.StatusCode)
	}

	mr := multipart.NewReader(streamResp.Body, "frame")
	frameCount := 0
	for {
		part, pErr := mr.NextPart()
		if pErr == io.EOF {
			break
		}
		if pErr != nil {
			t.Fatalf("read mjpeg frame %d: %v", frameCount, pErr)
		}
		raw, _ := io.ReadAll(part)
		_ = part.Close()
		if frameCount == 0 {
			img, decErr := jpeg.Decode(bytes.NewReader(raw))
			if decErr != nil {
				t.Fatalf("decode first Rickroll MJPEG frame: %v", decErr)
			}
			if img.Bounds().Dx() != 960 || img.Bounds().Dy() != 720 {
				t.Fatalf("expected 960x720 Rickroll frame, got %dx%d", img.Bounds().Dx(), img.Bounds().Dy())
			}
		}
		frameCount++
	}
	if frameCount < 45 || frameCount > 52 {
		t.Fatalf("expected ~50 MJPEG frames in 1.0s at 50 fps, got %d", frameCount)
	}

	// 3. Verify both stock images serve valid Preview and Backdrop JPEGs
	for _, imgAsset := range seeded[1:] {
		for _, sub := range []string{"thumbnail", "backdrop"} {
			r, _ := http.NewRequest("GET", ts.URL+"/api/assets/"+imgAsset.ID+"/"+sub, nil)
			r.Header.Set("x-api-key", "demo-key")
			res, rErr := ts.Client().Do(r)
			if rErr != nil {
				t.Fatalf("GET %s/%s: %v", imgAsset.RelPath, sub, rErr)
			}
			data, _ := io.ReadAll(res.Body)
			_ = res.Body.Close()
			if res.StatusCode != http.StatusOK {
				t.Fatalf("expected 200 on %s/%s, got %d", imgAsset.RelPath, sub, res.StatusCode)
			}
			if _, decErr := jpeg.Decode(bytes.NewReader(data)); decErr != nil {
				t.Fatalf("decode %s/%s jpeg: %v", imgAsset.RelPath, sub, decErr)
			}
		}
	}
}
