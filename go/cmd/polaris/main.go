// polaris: KernelProject2's web browser (named after the North Star, for finding your way), a
// window in Lumen. An address bar (addresses, or searches
// that go to DuckDuckGo), back, forward and reload, and the page: HTML laid out as text with
// clickable links (page.go). Pages come over the network with Go's own HTTP and TLS.
//
//	polaris [address]
package main

import (
	"fmt"
	"image"
	"math"
	"net/url"
	"os"
	"strings"
	"time"
	"unicode/utf8"

	"kernelproject2/ui"
	"kernelproject2/wayland"
)

const (
	barH      = 44
	statusH   = 22
	barColor  = 0x2b2f38
	fieldBg   = 0x1d2027
	fieldEdit = 0x4ea1ff
	barText   = 0xe9edf3
	barDim    = 0x8a93a3
	paper     = 0xffffff
)

type entry struct {
	url    *url.URL
	scroll int
}

type browser struct {
	a       *wayland.App
	win     *wayland.Window
	ui      *ui.Font
	cur     *page
	data    fetched // the page as fetched, to lay out again at a new width
	scroll  int
	back    []entry
	forward []entry

	address  string
	editing  bool
	fresh    bool // the address was just focused: typing replaces it
	loading  string
	results  chan result
	hover    string
	status   string
	laidOutW int

	images    *imageCache
	imgQueue  []string
	imgActive int
	imgDone   chan imgResult
	focus     *field // the form field being typed in
}

type imgResult struct {
	src string
	img image.Image
}

func main() {
	if len(os.Args) > 1 && os.Args[1] == "--shot" {
		shot(os.Args[2:])
		return
	}
	a, err := wayland.NewApp()
	if err != nil {
		fmt.Fprintln(os.Stderr, "polaris:", err)
		os.Exit(1)
	}
	win, err := wayland.NewWindow(a, "Polaris", 1000, 720)
	if err != nil {
		fmt.Fprintln(os.Stderr, "polaris:", err)
		os.Exit(1)
	}
	b := &browser{a: a, win: win, ui: ui.LoadFont(14), results: make(chan result, 1),
		images: newImageCache(), imgDone: make(chan imgResult, 64)}
	win.Close = a.Quit
	win.Draw = b.draw
	win.Pointer = b.pointer
	win.Scroll = func(dy float64) { b.scrollBy(int(dy * 4)) }
	win.Key = b.key
	win.Leave = func() { b.setHover("") }
	// Results come from another goroutine: look for them often while loading.
	a.TickEvery = 50 * time.Millisecond
	a.Tick = b.tick

	start := "about:start"
	if len(os.Args) > 1 {
		start = os.Args[1]
	}
	b.go_(start)
	if err := a.Run(); err != nil {
		fmt.Fprintln(os.Stderr, "polaris:", err)
		os.Exit(1)
	}
}

// ---- navigating ----

// toURL turns what was typed into an address: a URL, a bare domain, or a search.
func toURL(s string) *url.URL {
	s = strings.TrimSpace(s)
	if s == "about:start" || s == "" {
		return &url.URL{Scheme: "about", Opaque: "start"}
	}
	if strings.Contains(s, "://") {
		if u, err := url.Parse(s); err == nil {
			return u
		}
	}
	if !strings.Contains(s, " ") && strings.Contains(s, ".") {
		if u, err := url.Parse("https://" + s); err == nil && u.Host != "" {
			return u
		}
	}
	u, _ := url.Parse("https://lite.duckduckgo.com/lite/?q=" + url.QueryEscape(s))
	return u
}

// go_ opens an address (and remembers the page left, for Back).
func (b *browser) go_(s string) {
	if b.cur != nil {
		b.back = append(b.back, entry{b.cur.url, b.scroll})
		b.forward = nil
	}
	b.load(request{u: toURL(s)}, 0)
}

func (b *browser) load(r request, scroll int) {
	u := r.u
	b.loading = u.String()
	b.address = b.loading
	b.editing = false
	b.status = "Loading " + u.Host + "…"
	b.win.Redraw()
	b.focus = nil
	b.imgQueue = nil
	go func() { b.results <- result{fetch(r), scroll} }()
}

// A fetched page, and where to scroll it to (back and forward return to where you were).
type result struct {
	f      fetched
	scroll int
}

func (b *browser) tick() {
	select {
	case r := <-b.results:
		b.loading = ""
		b.data = r.f
		if r.f.err != nil {
			b.data = errorPage(r.f.url, r.f.err)
		}
		b.layout()
		b.imgQueue = append(b.imgQueue[:0], b.cur.images...)
		b.startImages()
		b.scroll = r.scroll
		b.clampScroll()
		b.address = b.cur.url.String()
		if b.cur.url.Scheme == "about" {
			b.address = ""
		}
		title := b.cur.title
		if title == "" {
			title = b.cur.url.Host
		}
		if b.cur.url.Scheme == "about" {
			b.win.SetTitle("Polaris")
		} else {
			b.win.SetTitle(title + " — Polaris")
		}
		b.status = ""
		b.win.Redraw()
	default:
	}
	// Pictures that arrived: lay the page out again with them in.
	got := false
	for {
		select {
		case r := <-b.imgDone:
			b.imgActive--
			b.images.got[r.src] = r.img
			got = true
			continue
		default:
		}
		break
	}
	if got && b.cur != nil {
		b.layout()
		b.clampScroll()
		b.startImages()
		b.win.Redraw()
	}
}

// startImages fetches the page's pictures, four at a time.
func (b *browser) startImages() {
	if len(b.images.got) > 150 {
		*b.images = *newImageCache()
	}
	for b.imgActive < 4 && len(b.imgQueue) > 0 {
		src := b.imgQueue[0]
		b.imgQueue = b.imgQueue[1:]
		if _, have := b.images.got[src]; have {
			continue
		}
		b.imgActive++
		go func() { b.imgDone <- imgResult{src, fetchImage(src)} }()
	}
	if b.imgActive > 0 {
		b.status = "Loading pictures…"
	} else if b.loading == "" {
		b.status = ""
	}
}

// layout lays the page out (again), keeping what was typed into its forms.
func (b *browser) layout() {
	var typed [][]string
	focusAt := [2]int{-1, -1}
	if b.cur != nil {
		for i, f := range b.cur.forms {
			var vals []string
			for j, fl := range f.fields {
				vals = append(vals, fl.value)
				if fl == b.focus {
					focusAt = [2]int{i, j}
				}
			}
			typed = append(typed, vals)
		}
	}
	old := b.cur
	b.laidOutW = b.win.W
	b.cur = layoutPage(b.data, b.win.W, b.viewH(), b.images)
	b.focus = nil
	if old != nil && old.url == b.cur.url {
		for i, f := range b.cur.forms {
			for j, fl := range f.fields {
				if i < len(typed) && j < len(typed[i]) {
					fl.value = typed[i][j]
				}
				if focusAt == [2]int{i, j} {
					b.focus = fl
				}
			}
		}
	}
}

func (b *browser) goBack() {
	if len(b.back) == 0 {
		return
	}
	e := b.back[len(b.back)-1]
	b.back = b.back[:len(b.back)-1]
	if b.cur != nil {
		b.forward = append(b.forward, entry{b.cur.url, b.scroll})
	}
	b.load(request{u: e.url}, e.scroll)
}

func (b *browser) goForward() {
	if len(b.forward) == 0 {
		return
	}
	e := b.forward[len(b.forward)-1]
	b.forward = b.forward[:len(b.forward)-1]
	if b.cur != nil {
		b.back = append(b.back, entry{b.cur.url, b.scroll})
	}
	b.load(request{u: e.url}, e.scroll)
}

func (b *browser) reload() {
	if b.cur != nil {
		b.load(request{u: b.cur.url}, b.scroll)
	}
}

// submit sends a form (by a button, or Enter in one of its boxes).
func (b *browser) submit(f *form, by *field) {
	if f == nil || f.action == nil {
		return
	}
	vals := f.values(by)
	if b.cur != nil {
		b.back = append(b.back, entry{b.cur.url, b.scroll})
		b.forward = nil
	}
	if f.method == "POST" {
		b.load(request{u: f.action, method: "POST", form: vals}, 0)
		return
	}
	u := *f.action
	u.RawQuery = vals.Encode()
	b.load(request{u: &u}, 0)
}

// ---- scrolling ----

func (b *browser) viewH() int { return b.win.H - barH - statusH }

func (b *browser) clampScroll() {
	most := 0
	if b.cur != nil {
		most = max(0, b.cur.height-b.viewH())
	}
	b.scroll = min(max(b.scroll, 0), most)
}

func (b *browser) scrollBy(d int) {
	old := b.scroll
	b.scroll += d
	b.clampScroll()
	if b.scroll != old {
		b.win.Redraw()
	}
}

// ---- drawing ----

func (b *browser) buttonRects() (back, fwd, reload, field image.Rectangle) {
	back = image.Rect(8, 8, 36, 36)
	fwd = image.Rect(40, 8, 68, 36)
	reload = image.Rect(72, 8, 100, 36)
	field = image.Rect(110, 8, b.win.W-12, 36)
	return
}

func (b *browser) draw(px []uint32, w, h int) {
	if b.cur != nil && b.laidOutW != w {
		b.layout()
		b.clampScroll()
	}
	c := ui.Canvas{Pix: px, W: w, H: h}
	bg := uint32(paper)
	if b.cur != nil {
		bg = b.cur.bg
	}
	c.Fill(image.Rect(0, barH, w, h-statusH), bg)
	b.drawPage(c)
	b.drawBar(c)
	// The status bar.
	c.Fill(image.Rect(0, h-statusH, w, h), 0xf1f3f5)
	c.Fill(image.Rect(0, h-statusH, w, h-statusH+1), 0xd8dce1)
	status := b.status
	if status == "" {
		status = b.hover
	}
	if b.ui != nil && status != "" {
		b.ui.Text(c, 10, h-6, b.ui.Fit(status, w-20), dimColor)
	}
}

func (b *browser) drawBar(c ui.Canvas) {
	w := c.W
	c.Fill(image.Rect(0, 0, w, barH), barColor)
	back, fwd, reload, field := b.buttonRects()
	arrow := func(r image.Rectangle, left bool, on bool) {
		col := uint32(barText)
		if !on {
			col = 0x5a606c
		}
		cx, cy := float64(r.Min.X+r.Dx()/2), float64(r.Min.Y+r.Dy()/2)
		for i := 0; i < 7; i++ {
			d := float64(i)
			if left {
				c.Circle(cx-4+d, cy-d*0.0, 1.2, col)
				c.Circle(cx-4+d*0.8, cy-d*0.8, 1.2, col)
				c.Circle(cx-4+d*0.8, cy+d*0.8, 1.2, col)
			} else {
				c.Circle(cx+4-d, cy, 1.2, col)
				c.Circle(cx+4-d*0.8, cy-d*0.8, 1.2, col)
				c.Circle(cx+4-d*0.8, cy+d*0.8, 1.2, col)
			}
		}
	}
	arrow(back, true, len(b.back) > 0)
	arrow(fwd, false, len(b.forward) > 0)
	// Reload: a ring with a gap.
	cx, cy := float64(reload.Min.X+reload.Dx()/2), float64(reload.Min.Y+reload.Dy()/2)
	for i := 0; i < 300; i += 12 {
		ang := float64(i) * 3.14159 / 180
		c.Circle(cx+7*math.Cos(ang), cy-7*math.Sin(ang), 1.2, barText)
	}
	c.Circle(cx+7, cy-3, 2, barText)

	edge := uint32(fieldBg)
	if b.editing {
		edge = fieldEdit
	}
	c.RoundRect(field, 8, edge, 255)
	c.RoundRect(field.Inset(2), 7, fieldBg, 255)
	if b.ui == nil {
		return
	}
	text, col := b.address, uint32(barText)
	if text == "" && !b.editing {
		text, col = "Search or type an address", barDim
	}
	room := field.Dx() - 24
	shown := text
	// While typing, keep the end (where the cursor is) in view.
	for b.ui.Width(shown) > room && len(shown) > 0 {
		if b.editing {
			_, n := utf8.DecodeRuneInString(shown)
			shown = shown[n:]
		} else {
			shown = b.ui.Fit(text, room)
			break
		}
	}
	if b.editing && b.fresh && text != "" {
		c.Blend(image.Rect(field.Min.X+10, field.Min.Y+6, field.Min.X+12+b.ui.Width(shown), field.Max.Y-6), 0x3e4f6e, 255)
	}
	tw := b.ui.Text(c, field.Min.X+12, field.Min.Y+19, shown, col)
	if b.editing {
		c.Fill(image.Rect(field.Min.X+12+tw+1, field.Min.Y+6, field.Min.X+14+tw, field.Max.Y-6), barText)
	}
	if b.loading != "" {
		// A thin bar along the bottom while a page loads.
		c.Fill(image.Rect(0, barH-2, w, barH), fieldEdit)
	}
}

func (b *browser) drawPage(c ui.Canvas) {
	if b.cur == nil {
		return
	}
	paintPage(c, b.cur, 0, barH-b.scroll, image.Rect(0, barH, c.W, c.H-statusH), b.hover, b.focus, b.ui)
}

// ---- input ----

// runAt is what's under a point in the window that does something when clicked (a link, a
// button, a box to type in), if anything: the topmost, as the last drawn is on top.
func (b *browser) runAt(x, y float64) *run {
	if b.cur == nil || int(y) < barH || int(y) > b.win.H-statusH {
		return nil
	}
	py := int(y) - barH + b.scroll
	for i := len(b.cur.runs) - 1; i >= 0; i-- {
		r := &b.cur.runs[i]
		if int(x) >= r.x && int(x) < r.x+r.w && py >= r.y && py < r.y+r.h {
			if r.st.href != "" || r.kind == runField || r.kind == runHit {
				return r
			}
		}
	}
	return nil
}

func (b *browser) linkAt(x, y float64) string {
	if r := b.runAt(x, y); r != nil {
		return r.st.href
	}
	return ""
}

func (b *browser) setHover(h string) {
	if h != b.hover {
		b.hover = h
		b.win.Redraw()
	}
}

func (b *browser) pointer(x, y float64, button uint32, pressed bool) {
	b.setHover(b.linkAt(x, y))
	if button != wayland.ButtonLeft || !pressed {
		return
	}
	pt := image.Pt(int(x), int(y))
	back, fwd, reload, field := b.buttonRects()
	switch {
	case pt.In(back):
		b.goBack()
	case pt.In(fwd):
		b.goForward()
	case pt.In(reload):
		b.reload()
	case pt.In(field):
		b.editing, b.fresh = true, true
		if b.cur != nil && b.cur.url.Scheme != "about" {
			b.address = b.cur.url.String()
		}
		b.win.Redraw()
	default:
		if b.editing {
			b.editing = false
			b.win.Redraw()
		}
		r := b.runAt(x, y)
		switch {
		case r != nil && r.kind == runField:
			b.focus = r.fld
			b.win.Redraw()
		case r != nil && r.kind == runHit:
			b.submit(r.fld.form, r.fld)
		case b.hover != "":
			b.go_(b.hover)
		default:
			if b.focus != nil {
				b.focus = nil
				b.win.Redraw()
			}
		}
	}
}

// fieldKey types into the focused form field.
func (b *browser) fieldKey(code uint32, shift, ctrl bool) {
	fl := b.focus
	switch {
	case code == wayland.KeyEnter:
		b.submit(fl.form, nil)
		return
	case code == wayland.KeyEsc:
		b.focus = nil
	case code == wayland.KeyTab:
		b.focus = b.nextField(fl, shift)
	case code == wayland.KeyBackspace:
		if fl.value != "" && fl.kind == fieldText {
			_, n := utf8.DecodeLastRuneInString(fl.value)
			fl.value = fl.value[:len(fl.value)-n]
		}
	case ctrl && code == wayland.KeyV:
		if data, err := os.ReadFile("/dev/clipboard"); err == nil && fl.kind == fieldText {
			fl.value += strings.ReplaceAll(string(data), "\n", " ")
		}
	default:
		ch := wayland.KeyChar(code, shift)
		if ch >= ' ' && !ctrl && fl.kind == fieldText {
			fl.value += string(ch)
		}
	}
	b.win.Redraw()
}

// nextField is the box after (or before) fl on the page, round to the first.
func (b *browser) nextField(fl *field, backwards bool) *field {
	var all []*field
	for _, r := range b.cur.runs {
		if r.kind == runField && r.fld.kind == fieldText {
			all = append(all, r.fld)
		}
	}
	if len(all) == 0 {
		return nil
	}
	for i, f := range all {
		if f == fl {
			if backwards {
				return all[(i+len(all)-1)%len(all)]
			}
			return all[(i+1)%len(all)]
		}
	}
	return all[0]
}

func (b *browser) key(code uint32, pressed, shift, ctrl bool) {
	if !pressed {
		return
	}
	if ctrl && code == wayland.KeyL || code == wayland.KeyF6 {
		b.editing, b.fresh = true, true
		b.win.Redraw()
		return
	}
	if code == wayland.KeyF5 || ctrl && code == wayland.KeyR {
		b.reload()
		return
	}
	if b.editing {
		b.editKey(code, shift, ctrl)
		return
	}
	if b.focus != nil {
		b.fieldKey(code, shift, ctrl)
		return
	}
	if code == wayland.KeyTab && b.cur != nil {
		b.focus = b.nextField(nil, shift)
		b.win.Redraw()
		return
	}
	page := b.viewH() - 40
	switch code {
	case wayland.KeyBackspace:
		b.goBack()
	case wayland.KeyUp:
		b.scrollBy(-48)
	case wayland.KeyDown:
		b.scrollBy(48)
	case wayland.KeyPageUp:
		b.scrollBy(-page)
	case wayland.KeyPageDown:
		b.scrollBy(page)
	case wayland.KeySpace:
		if shift {
			b.scrollBy(-page)
		} else {
			b.scrollBy(page)
		}
	case wayland.KeyHome:
		b.scrollBy(-b.scroll)
	case wayland.KeyEnd:
		b.scrollBy(1 << 30)
	}
}

func (b *browser) editKey(code uint32, shift, ctrl bool) {
	switch {
	case code == wayland.KeyEnter:
		if strings.TrimSpace(b.address) != "" {
			b.go_(b.address)
		}
		return
	case code == wayland.KeyEsc:
		b.editing = false
		if b.cur != nil && b.cur.url.Scheme != "about" {
			b.address = b.cur.url.String()
		} else {
			b.address = ""
		}
	case code == wayland.KeyBackspace:
		if b.fresh {
			b.address = ""
		} else if b.address != "" {
			_, n := utf8.DecodeLastRuneInString(b.address)
			b.address = b.address[:len(b.address)-n]
		}
	case ctrl && code == wayland.KeyV:
		// Paste from the shared clipboard.
		if data, err := os.ReadFile("/dev/clipboard"); err == nil {
			if b.fresh {
				b.address = ""
			}
			b.address += strings.TrimSpace(strings.ReplaceAll(string(data), "\n", " "))
		}
	default:
		ch := wayland.KeyChar(code, shift)
		if ch < ' ' || ctrl {
			return
		}
		if b.fresh {
			b.address = ""
		}
		b.address += string(ch)
	}
	b.fresh = false
	b.win.Redraw()
}
