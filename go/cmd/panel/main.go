// panel: the bar along the top of Lumen's screen. On the left the Apps menu, then a button for
// each open window (click to bring it forward, again to minimize it), and on the right the clock
// and the menu for leaving: lock, log out, restart, shut down. Lumen starts it.
package main

import (
	"fmt"
	"image"
	"image/color"
	"image/png"
	"math"
	"os"
	"os/exec"
	"strings"
	"time"

	"kite/ui"
	"kite/wayland"
)

const (
	barH      = 34
	appsW     = 92
	menuW     = 260
	menuRow   = 40
	menuPad   = 8
	bg        = 0x1b1e24
	line      = 0x2c313a
	text      = 0xe9edf3
	dim       = 0x8a93a3
	hover     = 0x2c3240
	active    = 0x343c4d
	accent    = 0x4ea1ff
	menuBg    = 0x22262e
	menuHover = 0x323a4a
	danger    = 0x8f3a3a
	leaveW    = 40 // the leaving menu's button, at the right end
	headH     = 30 // a heading in a menu
	colRows   = 17 // how many apps go in one column
)

// What the pointer can be over in the bar, besides the window buttons (0, 1, ...).
const (
	onNothing = -1
	onApps    = -2
	onLeave   = -3
)

// An app the menu offers, or (with an action) something Lumen does.
type app struct {
	name, path, icon string
	needs            string      // another program it can't do without
	action           string      // sent to Lumen (LUMEN_CONTROL) instead of starting a program
	args             []string    // what the program is started with
	picture          image.Image // its own icon, for what Software installed
	sure             bool        // asks again before doing it
}

// What the Apps menu offers below the apps, when Lumen listens.
var extras = []app{
	{name: "Next Wallpaper", icon: "preferences-desktop-wallpaper", action: "wallpaper next"},
}

// What the leaving menu offers: in a session the login screen started, or in a Lumen started by
// hand from the command line.
var leaving = []app{
	{name: "Lock", action: "lock"},
	{name: "Log Out", action: "logout"},
	{name: "Restart", action: "restart", sure: true},
	{name: "Shut Down", action: "shutdown", sure: true},
}
var leavingByHand = []app{{name: "Leave Lumen", action: "logout"}}

const sepH = 9 // the line between the apps and the extras

// The apps, shown when they're installed. The toolkit's apps (Files, Calculator, ...) are Wayland
// windows inside Lumen; Terminal is still a text window the kernel draws, over Lumen's.
var catalog = []app{
	{name: "Terminal", path: "/bin/terminal", icon: "utilities-terminal"},
	{name: "Files", path: "/bin/files", icon: "system-file-manager"},
	{name: "Text Editor", path: "/bin/textedit", icon: "accessories-text-editor"},
	{name: "Calculator", path: "/bin/calc", icon: "accessories-calculator"},
	{name: "Clock", path: "/bin/clock", icon: "clock"},
	{name: "Polaris", path: "/bin/polaris", icon: "internet-web-browser"},
	{name: "Sketch", path: "/bin/sketch", icon: "applications-graphics"},
	{name: "Software", path: "/bin/software", icon: "system-software-install"},
	{name: "System Monitor", path: "/bin/sysmon", icon: "utilities-system-monitor"},
	{name: "Settings", path: "/bin/settings", icon: "preferences-system"},
	{name: "Desktop Settings", path: "/bin/desktop-settings", icon: "preferences-desktop"},
	{name: "Doom", path: "/bin/doom", icon: "applications-games", needs: "/bin/chocolate-doom"},
	{name: "Install Kite", path: "/bin/install", icon: "drive-harddisk"},
}

type panel struct {
	a        *wayland.App
	bar      *wayland.Layer
	menu     *wayland.Layer
	menuOf   int   // which button the open menu belongs to: onApps or onLeave
	rows     []row // what's in it
	menuSize image.Point
	armed    int // the row that was clicked once and asks "are you sure", or -1
	wins     *wayland.Toplevels
	font     *ui.Font
	bold     *ui.Font
	control  *os.File
	hoverAt  int // which part of the bar is under the pointer
	menuAt   int
	tasks    []taskButton
	minute   int
	menuWent time.Time
}

// A line of the open menu: something to choose, a heading, or (with no name) a separator.
type row struct {
	app
	r       image.Rectangle
	heading bool
}

func (r row) choosable() bool { return !r.heading && r.name != "" }

type taskButton struct {
	r image.Rectangle
	w *wayland.Toplevel
}

func main() {
	a, err := wayland.NewApp()
	if err != nil {
		fmt.Fprintln(os.Stderr, "panel:", err)
		os.Exit(1)
	}
	p := &panel{a: a, font: ui.LoadFont(13), bold: ui.LoadFont(14), hoverAt: onNothing, menuAt: -1, armed: -1}
	if os.Getenv("LUMEN_CONTROL") == "3" {
		p.control = os.NewFile(3, "lumen-control")
	}
	p.bar, err = wayland.NewLayer(a, wayland.LayerOptions{
		Layer:     wayland.LayerTop,
		Anchor:    wayland.AnchorTop | wayland.AnchorLeft | wayland.AnchorRight,
		H:         barH,
		Exclusive: barH,
		Namespace: "panel",
	})
	if err != nil {
		fmt.Fprintln(os.Stderr, "panel:", err)
		os.Exit(1)
	}
	p.bar.Draw = p.drawBar
	p.bar.Pointer = p.barPointer
	p.bar.Leave = func() { p.setHover(onNothing) }
	p.wins = wayland.WatchToplevels(a)
	if p.wins != nil {
		p.wins.Changed = p.bar.Redraw
	}
	a.TickEvery = 5 * time.Second
	a.Tick = func() {
		// Every few seconds: the minute may have turned, or the clock's format changed.
		p.bar.Redraw()
	}
	if err := a.Run(); err != nil {
		fmt.Fprintln(os.Stderr, "panel:", err)
		os.Exit(1)
	}
}

// ---- the bar ----

func (p *panel) drawBar(px []uint32, w, h int) {
	c := ui.Canvas{Pix: px, W: w, H: h}
	c.Fill(c.Bounds(), bg)
	c.Fill(image.Rect(0, h-1, w, h), line)

	// Apps.
	apps := image.Rect(4, 4, appsW, h-4)
	if p.menu != nil && p.menuOf == onApps {
		c.RoundRect(apps, 6, active, 255)
	} else if p.hoverAt == onApps {
		c.RoundRect(apps, 6, hover, 255)
	}
	drawGrid(c, 16, h/2)
	p.bold.Text(c, 34, h/2+5, "Apps", text)

	// The leaving menu's button, and the clock beside it.
	right := w - 16
	if p.control != nil {
		b := image.Rect(w-leaveW, 4, w-4, h-4)
		if p.menu != nil && p.menuOf == onLeave {
			c.RoundRect(b, 6, active, 255)
		} else if p.hoverAt == onLeave {
			c.RoundRect(b, 6, hover, 255)
		}
		drawPower(c, (b.Min.X+b.Max.X)/2, h/2)
		right = w - leaveW - 8
	}
	now := time.Now()
	p.minute = now.Minute()
	clock := now.Format("Mon 2 Jan   " + clockFormat())
	cw := p.bold.Width(clock)
	p.bold.Text(c, right-cw, h/2+5, clock, text)

	// A button for each window.
	p.tasks = p.tasks[:0]
	if p.wins == nil {
		return
	}
	start, end := appsW+12, right-cw-16
	n := len(p.wins.List)
	if n == 0 || end-start < 40 {
		return
	}
	each := min(220, (end-start)/n)
	for i, win := range p.wins.List {
		r := image.Rect(start+i*each, 4, start+(i+1)*each-4, h-4)
		p.tasks = append(p.tasks, taskButton{r, win})
		switch {
		case win.Activated && !win.Minimized:
			c.RoundRect(r, 6, active, 255)
			c.Fill(image.Rect(r.Min.X+10, r.Max.Y-2, r.Max.X-10, r.Max.Y), accent)
		case p.hoverAt == i:
			c.RoundRect(r, 6, hover, 255)
		}
		title := win.Title
		if title == "" {
			title = win.AppID
		}
		col := uint32(text)
		if win.Minimized {
			col = dim
		}
		p.font.Text(c, r.Min.X+12, h/2+5, p.font.Fit(title, r.Dx()-24), col)
	}
}

// clockFormat is the clock's time format, as Desktop Settings says (~/.config/lumen.conf).
func clockFormat() string {
	data, err := os.ReadFile(home() + "/.config/lumen.conf")
	if err == nil && strings.Contains(string(data), "clock=12") {
		return "3:04 PM"
	}
	return "15:04"
}

func home() string {
	if h := os.Getenv("HOME"); h != "" {
		return h
	}
	return "/root"
}

// drawPower draws the power sign, centered at (cx, cy): a ring open at the top, and a stroke in
// the gap.
func drawPower(c ui.Canvas, cx, cy int) {
	const r = 6.0
	for i := 0; i <= 44; i++ {
		// From 35 degrees right of the top all the way round to 35 degrees left of it.
		a := (35 + float64(i)*290/44) * math.Pi / 180
		c.Circle(float64(cx)+r*math.Sin(a), float64(cy)+0.5-r*math.Cos(a), 0.95, text)
	}
	for y := -7; y <= -1; y++ {
		c.Circle(float64(cx), float64(cy+y)+0.5, 0.95, text)
	}
}

// drawGrid draws the Apps button's nine dots, centered at (cx, cy).
func drawGrid(c ui.Canvas, cx, cy int) {
	for i := -1; i <= 1; i++ {
		for j := -1; j <= 1; j++ {
			c.Circle(float64(cx+i*5)+0.5, float64(cy+j*5)+0.5, 1.6, text)
		}
	}
}

func (p *panel) partAt(x, y float64) int {
	pt := image.Pt(int(x), int(y))
	if pt.In(image.Rect(0, 0, appsW, barH)) {
		return onApps
	}
	if p.control != nil && pt.X >= p.bar.W-leaveW {
		return onLeave
	}
	for i, t := range p.tasks {
		if pt.In(t.r) {
			return i
		}
	}
	return onNothing
}

func (p *panel) setHover(at int) {
	if at != p.hoverAt {
		p.hoverAt = at
		p.bar.Redraw()
	}
}

func (p *panel) barPointer(x, y float64, button uint32, pressed bool) {
	at := p.partAt(x, y)
	p.setHover(at)
	if button != wayland.ButtonLeft || !pressed {
		return
	}
	switch {
	case at == onApps || at == onLeave:
		// The click that took the keyboard from the menu (and so closed it) shouldn't reopen it.
		if p.menu != nil {
			p.closeMenu()
		} else if time.Since(p.menuWent) > 300*time.Millisecond || p.menuOf != at {
			p.openMenu(at)
		}
	case at >= 0:
		w := p.tasks[at].w
		if w.Activated && !w.Minimized {
			w.Minimize()
		} else {
			w.Activate()
		}
	}
}

// ---- the menus ----

// appsMenu fills in the Apps menu: the apps, then what Lumen can do, and beside them what
// Software installed (read afresh each time, so something just installed is there).
func (p *panel) appsMenu() {
	y := menuPad
	add := func(ap app) {
		p.rows = append(p.rows, row{app: ap, r: image.Rect(menuPad, y, menuW-menuPad, y+menuRow)})
		y += menuRow
	}
	for _, ap := range catalog {
		if wayland.Exists(ap.path) && (ap.needs == "" || wayland.Exists(ap.needs)) || os.Getenv("PANEL_ALL_APPS") != "" {
			add(ap)
		}
	}
	if len(p.rows) == 0 {
		p.rows = append(p.rows, row{app: app{name: "No apps installed"}, r: image.Rect(menuPad, y, menuW-menuPad, y+headH), heading: true})
		y += headH
	}
	if p.control != nil {
		p.rows = append(p.rows, row{r: image.Rect(menuPad, y, menuW-menuPad, y+sepH)})
		y += sepH
		for _, ap := range extras {
			add(ap)
		}
	}
	w, h := menuW, y
	for i, ap := range installed() {
		col, at := i/(colRows-1), i%(colRows-1)
		x := menuW * (1 + col)
		if at == 0 {
			title := ""
			if col == 0 {
				title = "Installed with Software"
			}
			if title != "" {
				p.rows = append(p.rows, row{app: app{name: title}, r: image.Rect(x+menuPad, menuPad, x+menuW-menuPad, menuPad+headH), heading: true})
			}
			w = x + menuW
		}
		y := menuPad + headH + at*menuRow
		p.rows = append(p.rows, row{app: ap, r: image.Rect(x+menuPad, y, x+menuW-menuPad, y+menuRow)})
		h = max(h, y+menuRow)
	}
	p.menuSize = image.Pt(w, h+menuPad)
}

// leaveMenu fills in the leaving menu: who is logged in, and the ways out.
func (p *panel) leaveMenu() {
	const w = 190
	y := menuPad
	items := leavingByHand
	if os.Getenv("LUMEN_SESSION") != "" {
		items = leaving
	}
	if who := os.Getenv("USER"); who != "" {
		p.rows = append(p.rows, row{app: app{name: who}, r: image.Rect(menuPad, y, w-menuPad, y+headH), heading: true})
		y += headH
	}
	for _, ap := range items {
		p.rows = append(p.rows, row{app: ap, r: image.Rect(menuPad, y, w-menuPad, y+34)})
		y += 34
	}
	p.menuSize = image.Pt(w, y+menuPad)
}

// installed lists what Software put on the disk (user/src/lib/software.zig has the format).
func installed() []app {
	const store = "/root/.local/software"
	dirs, _ := os.ReadDir(store)
	var out []app
	for _, d := range dirs {
		info, err := os.ReadFile(store + "/" + d.Name() + "/.package/info")
		if err != nil {
			continue
		}
		var ap app
		run, terminal := "", false
		for _, l := range strings.Split(string(info), "\n") {
			key, value, _ := strings.Cut(strings.TrimSpace(l), ": ")
			switch key {
			case "Title":
				ap.name = value
			case "Run":
				run = value
			case "Terminal":
				terminal = value == "yes"
			}
		}
		if run == "" || ap.name == "" {
			continue // a library others need, not something to start
		}
		if terminal {
			ap.path, ap.args = "/bin/terminal", []string{"-e", run}
		} else {
			ap.path, ap.args = "/bin/fresh", []string{"-c", run}
		}
		if f, err := os.Open(store + "/" + d.Name() + "/.package/icon.png"); err == nil {
			if img, err := png.Decode(f); err == nil {
				ap.picture = shrink(img, 32)
			}
			f.Close()
		}
		out = append(out, ap)
	}
	return out
}

// shrink scales a picture to size x size, averaging the pixels that fall together.
func shrink(img image.Image, size int) image.Image {
	b := img.Bounds()
	if b.Dx() == size && b.Dy() == size {
		return img
	}
	out := image.NewRGBA(image.Rect(0, 0, size, size))
	for y := range size {
		for x := range size {
			x0, x1 := b.Min.X+x*b.Dx()/size, b.Min.X+max((x+1)*b.Dx()/size, x*b.Dx()/size+1)
			y0, y1 := b.Min.Y+y*b.Dy()/size, b.Min.Y+max((y+1)*b.Dy()/size, y*b.Dy()/size+1)
			var sum [4]uint32
			n := uint32((x1 - x0) * (y1 - y0))
			for sy := y0; sy < y1; sy++ {
				for sx := x0; sx < x1; sx++ {
					r, g, bl, a := img.At(sx, sy).RGBA()
					sum[0], sum[1], sum[2], sum[3] = sum[0]+r>>8, sum[1]+g>>8, sum[2]+bl>>8, sum[3]+a>>8
				}
			}
			out.SetRGBA(x, y, color.RGBA{uint8(sum[0] / n), uint8(sum[1] / n), uint8(sum[2] / n), uint8(sum[3] / n)})
		}
	}
	return out
}

func (p *panel) openMenu(of int) {
	p.rows, p.menuOf, p.armed = nil, of, -1
	opts := wayland.LayerOptions{
		Layer:     wayland.LayerOverlay,
		Anchor:    wayland.AnchorTop | wayland.AnchorLeft,
		Keyboard:  wayland.KeyboardExclusive,
		Margin:    [4]int{barH + 4, 0, 0, 4},
		Namespace: "panel-menu",
	}
	if of == onApps {
		p.appsMenu()
	} else {
		p.leaveMenu()
		opts.Anchor = wayland.AnchorTop | wayland.AnchorRight
		opts.Margin = [4]int{barH + 4, 4, 0, 0}
	}
	opts.W, opts.H = p.menuSize.X, p.menuSize.Y
	m, err := wayland.NewLayer(p.a, opts)
	if err != nil {
		return
	}
	p.menu = m
	p.menuAt = -1
	m.Draw = p.drawMenu
	m.Pointer = p.menuPointer
	m.Leave = func() { p.setMenuHover(-1) }
	m.Key = p.menuKey
	m.KeyboardLeave = p.closeMenu // clicking anywhere else
	m.Closed = p.closeMenu
	p.bar.Redraw()
}

func (p *panel) closeMenu() {
	if p.menu == nil {
		return
	}
	p.menu.Destroy()
	p.menu = nil
	p.menuWent = time.Now()
	p.bar.Redraw()
}

func (p *panel) drawMenu(px []uint32, w, h int) {
	c := ui.Canvas{Pix: px, W: w, H: h}
	c.Fill(c.Bounds(), menuBg)
	// A one-pixel edge.
	c.Fill(image.Rect(0, 0, w, 1), line)
	c.Fill(image.Rect(0, h-1, w, h), line)
	c.Fill(image.Rect(0, 0, 1, h), line)
	c.Fill(image.Rect(w-1, 0, w, h), line)
	for x := menuW; p.menuOf == onApps && x < w; x += menuW {
		c.Fill(image.Rect(x, menuPad, x+1, h-menuPad), line)
	}
	for i, it := range p.rows {
		r := it.r
		mid := (r.Min.Y+r.Max.Y)/2 + 5
		switch {
		case it.heading:
			p.font.Text(c, r.Min.X+10, mid, p.font.Fit(it.name, r.Dx()-20), dim)
			continue
		case it.name == "":
			c.Fill(image.Rect(r.Min.X+8, r.Min.Y+sepH/2, r.Max.X-8, r.Min.Y+sepH/2+1), line)
			continue
		case i == p.armed:
			c.RoundRect(r, 6, danger, 255)
		case i == p.menuAt:
			c.RoundRect(r, 6, menuHover, 255)
		}
		if p.menuOf == onLeave {
			name := it.name
			if i == p.armed {
				name = "Click again to " + strings.ToLower(name)
			}
			p.bold.Text(c, r.Min.X+10, mid, p.bold.Fit(name, r.Dx()-14), text)
			continue
		}
		icon := it.picture
		if icon == nil {
			icon = ui.Icon(it.icon, 32)
		}
		if icon != nil {
			ui.DrawIcon(c, icon, r.Min.X+6, r.Min.Y+4)
		} else {
			c.RoundRect(image.Rect(r.Min.X+6, r.Min.Y+4, r.Min.X+38, r.Min.Y+36), 8, 0x4b5365, 255)
		}
		p.bold.Text(c, r.Min.X+50, mid, p.bold.Fit(it.name, r.Dx()-56), text)
	}
}

func (p *panel) rowAt(x, y float64) int {
	for i, it := range p.rows {
		if it.choosable() && image.Pt(int(x), int(y)).In(it.r) {
			return i
		}
	}
	return -1
}

func (p *panel) setMenuHover(i int) {
	if i != p.menuAt && p.menu != nil {
		p.menuAt = i
		if i != p.armed {
			p.armed = -1
		}
		p.menu.Redraw()
	}
}

func (p *panel) menuPointer(x, y float64, button uint32, pressed bool) {
	i := p.rowAt(x, y)
	p.setMenuHover(i)
	if button == wayland.ButtonLeft && pressed && i >= 0 {
		p.pick(i)
	}
}

// pick does what row i is for (some ask once more first).
func (p *panel) pick(i int) {
	if p.rows[i].sure && p.armed != i {
		p.armed = i
		p.menu.Redraw()
		return
	}
	p.launch(p.rows[i].app)
}

// nextRow is the row to go to from the one under the pointer, down (1) or up (-1).
func (p *panel) nextRow(by int) int {
	n := len(p.rows)
	at := p.menuAt
	if at < 0 && by < 0 {
		at = 0
	}
	for range p.rows {
		at = ((at+by)%n + n) % n
		if p.rows[at].choosable() {
			return at
		}
	}
	return -1
}

func (p *panel) menuKey(code uint32, pressed, shift, ctrl bool) {
	if !pressed {
		return
	}
	switch code {
	case wayland.KeyEsc:
		p.closeMenu()
	case wayland.KeyDown:
		p.setMenuHover(p.nextRow(1))
	case wayland.KeyUp:
		p.setMenuHover(p.nextRow(-1))
	case wayland.KeyEnter:
		if p.menuAt >= 0 {
			p.pick(p.menuAt)
		}
	}
}

func (p *panel) launch(ap app) {
	p.closeMenu()
	if ap.action != "" {
		if p.control != nil {
			fmt.Fprintln(p.control, ap.action)
		}
		return
	}
	cmd := exec.Command(ap.path, ap.args...)
	cmd.Stdout, cmd.Stderr = os.Stderr, os.Stderr
	if err := cmd.Start(); err != nil {
		fmt.Fprintln(os.Stderr, "panel:", err)
		return
	}
	go cmd.Wait()
}
