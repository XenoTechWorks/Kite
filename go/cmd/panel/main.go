// panel: the bar along the top of Lumen's screen. On the left the Apps menu, then a button for
// each open window (click to bring it forward, again to minimize it), and the clock on the right.
// Lumen starts it.
package main

import (
	"fmt"
	"image"
	"os"
	"os/exec"
	"strings"
	"time"

	"kernelproject2/ui"
	"kernelproject2/wayland"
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
)

// An app the menu offers, or (with an action) something Lumen does.
type app struct {
	name, path, icon string
	action           string   // sent to Lumen (LUMEN_CONTROL) instead of starting a program
	args             []string // what the program is started with
	needs            string   // shown only when this is installed too
}

// What the menu offers below the apps, when Lumen listens.
var actions = []app{
	{name: "Next Wallpaper", icon: "preferences-desktop-wallpaper", action: "wallpaper next"},
	{name: "Switch to Vela", icon: "preferences-desktop", action: "switch vela"},
	{name: "Log Out", icon: "system-log-out", action: "logout"},
}

const sepH = 9 // the line between the apps and the actions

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
	{name: "Doom", path: "/bin/doom", icon: "applications-games"},
}

type panel struct {
	a        *wayland.App
	bar      *wayland.Layer
	menu     *wayland.Layer
	wins     *wayland.Toplevels
	font     *ui.Font
	bold     *ui.Font
	apps     []app
	nApps    int // how many of apps are programs (the rest are actions)
	control  *os.File
	hoverAt  int // which part of the bar is under the pointer: -1 none, -2 Apps, else a task
	menuAt   int
	tasks    []taskButton
	minute   int
	menuWent time.Time
}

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
	p := &panel{a: a, font: ui.LoadFont(13), bold: ui.LoadFont(14), hoverAt: -1, menuAt: -1}
	for _, ap := range catalog {
		if (wayland.Exists(ap.path) && (ap.needs == "" || wayland.Exists(ap.needs))) || os.Getenv("PANEL_ALL_APPS") != "" {
			p.apps = append(p.apps, ap)
		}
	}
	p.nApps = len(p.apps)
	if os.Getenv("LUMEN_CONTROL") == "3" {
		p.control = os.NewFile(3, "lumen-control")
		p.apps = append(p.apps, actions...)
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
	p.bar.Leave = func() { p.setHover(-1) }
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
	if p.menu != nil {
		c.RoundRect(apps, 6, active, 255)
	} else if p.hoverAt == -2 {
		c.RoundRect(apps, 6, hover, 255)
	}
	drawGrid(c, 16, h/2)
	p.bold.Text(c, 34, h/2+5, "Apps", text)

	// The clock, on the right.
	now := time.Now()
	p.minute = now.Minute()
	clock := now.Format("Mon 2 Jan   " + clockFormat())
	cw := p.bold.Width(clock)
	p.bold.Text(c, w-cw-16, h/2+5, clock, text)

	// A button for each window.
	p.tasks = p.tasks[:0]
	if p.wins == nil {
		return
	}
	start, end := appsW+12, w-cw-32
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

// clockFormat is the clock's time format, as Desktop Settings says (/root/.config/lumen.conf).
func clockFormat() string {
	data, err := os.ReadFile("/root/.config/lumen.conf")
	if err == nil && strings.Contains(string(data), "clock=12") {
		return "3:04 PM"
	}
	return "15:04"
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
		return -2
	}
	for i, t := range p.tasks {
		if pt.In(t.r) {
			return i
		}
	}
	return -1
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
	case at == -2:
		// The click that took the keyboard from the menu (and so closed it) shouldn't reopen it.
		if p.menu != nil {
			p.closeMenu()
		} else if time.Since(p.menuWent) > 300*time.Millisecond {
			p.openMenu()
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

// ---- the Apps menu ----

func (p *panel) openMenu() {
	h := p.rowRect(len(p.apps)-1, menuW).Max.Y + menuPad
	if len(p.apps) == 0 {
		h = 2*menuPad + menuRow
	}
	m, err := wayland.NewLayer(p.a, wayland.LayerOptions{
		Layer:     wayland.LayerOverlay,
		Anchor:    wayland.AnchorTop | wayland.AnchorLeft,
		W:         menuW,
		H:         h,
		Keyboard:  wayland.KeyboardExclusive,
		Margin:    [4]int{barH + 4, 0, 0, 4},
		Namespace: "panel-menu",
	})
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
	if len(p.apps) == 0 {
		p.font.Text(c, 16, menuPad+menuRow/2+5, "No apps installed", dim)
		return
	}
	if p.nApps < len(p.apps) && p.nApps > 0 {
		y := p.rowRect(p.nApps, w).Min.Y - sepH/2 - 1
		c.Fill(image.Rect(menuPad+8, y, w-menuPad-8, y+1), line)
	}
	for i, ap := range p.apps {
		r := p.rowRect(i, w)
		if i == p.menuAt {
			c.RoundRect(r, 6, menuHover, 255)
		}
		if icon := ui.Icon(ap.icon, 32); icon != nil {
			ui.DrawIcon(c, icon, r.Min.X+6, r.Min.Y+4)
		} else {
			c.RoundRect(image.Rect(r.Min.X+6, r.Min.Y+4, r.Min.X+38, r.Min.Y+36), 8, 0x4b5365, 255)
		}
		p.bold.Text(c, r.Min.X+50, r.Min.Y+menuRow/2+5, ap.name, text)
	}
}

// rowRect is where row i of the menu is (the actions come after a line).
func (p *panel) rowRect(i, w int) image.Rectangle {
	y := menuPad + i*menuRow
	if i >= p.nApps && p.nApps > 0 {
		y += sepH
	}
	return image.Rect(menuPad, y, w-menuPad, y+menuRow)
}

func (p *panel) rowAt(y float64) int {
	for i := range p.apps {
		r := p.rowRect(i, menuW)
		if int(y) >= r.Min.Y && int(y) < r.Max.Y {
			return i
		}
	}
	return -1
}

func (p *panel) setMenuHover(i int) {
	if i != p.menuAt && p.menu != nil {
		p.menuAt = i
		p.menu.Redraw()
	}
}

func (p *panel) menuPointer(x, y float64, button uint32, pressed bool) {
	i := p.rowAt(y)
	p.setMenuHover(i)
	if button == wayland.ButtonLeft && pressed && i >= 0 {
		p.launch(p.apps[i])
	}
}

func (p *panel) menuKey(code uint32, pressed, shift, ctrl bool) {
	if !pressed || len(p.apps) == 0 {
		return
	}
	switch code {
	case wayland.KeyEsc:
		p.closeMenu()
	case wayland.KeyDown:
		p.setMenuHover((p.menuAt + 1) % len(p.apps))
	case wayland.KeyUp:
		if p.menuAt <= 0 {
			p.setMenuHover(len(p.apps) - 1)
		} else {
			p.setMenuHover(p.menuAt - 1)
		}
	case wayland.KeyEnter:
		if p.menuAt >= 0 {
			p.launch(p.apps[p.menuAt])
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
