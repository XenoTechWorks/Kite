package main

// polaris --shot ADDRESS FILE.png [WIDTH [HEIGHT]]: lays a page out (with its pictures) and saves
// what it looks like, without a window: for trying pages out on any Linux PC.

import (
	"fmt"
	"image"
	"image/png"
	"net/url"
	"os"
	"strconv"
	"sync"
	"time"

	"kernelproject2/ui"
)

func shot(args []string) {
	if len(args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: polaris --shot ADDRESS FILE.png [WIDTH [HEIGHT]]")
		os.Exit(2)
	}
	w, h := 1000, 0
	if len(args) > 2 {
		w, _ = strconv.Atoi(args[2])
	}
	if len(args) > 3 {
		h, _ = strconv.Atoi(args[3])
	}
	start := time.Now()
	f := fetch(request{u: toURL(args[0])})
	if f.err != nil {
		f = errorPage(f.url, f.err)
	}
	fetchT := time.Since(start)
	images := newImageCache()
	view := 720
	p := layoutPage(f, w, view, images)
	// Pictures, until there are no new ones to get (each layout can find more).
	for round := 0; round < 4 && len(p.images) > 0; round++ {
		var mu sync.Mutex
		var wg sync.WaitGroup
		sem := make(chan struct{}, 8)
		for _, src := range p.images {
			if _, have := images.got[src]; have {
				continue
			}
			wg.Add(1)
			go func() {
				defer wg.Done()
				sem <- struct{}{}
				img := fetchImage(src)
				<-sem
				mu.Lock()
				images.got[src] = img
				mu.Unlock()
			}()
		}
		wg.Wait()
		p = layoutPage(f, w, view, images)
		fresh := false
		for _, src := range p.images {
			if _, have := images.got[src]; !have {
				fresh = true
			}
		}
		if !fresh {
			break
		}
	}
	t0 := time.Now()
	p = layoutPage(f, w, view, images)
	layoutT := time.Since(t0)
	if h <= 0 {
		h = min(max(p.height, 200), 6000)
	}
	c := ui.Canvas{Pix: make([]uint32, w*h), W: w, H: h}
	c.Fill(c.Bounds(), p.bg)
	paintPage(c, p, 0, 0, c.Bounds(), "", nil, ui.LoadFont(14))
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	for i, px := range c.Pix {
		img.Pix[i*4], img.Pix[i*4+1], img.Pix[i*4+2], img.Pix[i*4+3] = uint8(px>>16), uint8(px>>8), uint8(px), 255
	}
	out, err := os.Create(args[1])
	if err != nil {
		fmt.Fprintln(os.Stderr, "polaris:", err)
		os.Exit(1)
	}
	defer out.Close()
	png.Encode(out, img)
	if os.Getenv("POLARIS_DUMP") != "" {
		for _, r := range p.runs {
			fmt.Printf("kind=%d x=%d y=%d w=%d h=%d %q size=%.1f color=%06x a=%d\n", r.kind, r.x, r.y, r.w, r.h, r.text, r.st.size, r.st.color, r.st.alpha)
		}
	}
	u := f.url
	if u == nil {
		u = &url.URL{}
	}
	fmt.Printf("%s: %q, %d runs, %d pictures, %d style sheets, page %dpx tall; fetched in %v, laid out in %v\n",
		u, p.title, len(p.runs), len(images.got), len(f.sheets)-1, p.height, fetchT.Round(time.Millisecond), layoutT.Round(time.Millisecond))
}
