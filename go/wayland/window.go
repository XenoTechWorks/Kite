package wayland

import "errors"

// Window is a normal (xdg toplevel) window, with a title bar the compositor draws if it can.
type Window struct {
	*Surface
	xdgSurface, toplevel uint32
	closed               bool
	// Close: the user asked to close the window (the title bar's ×). Without it, the window
	// just reports Closed.
	Close func()
}

// NewWindow makes a window with a title.
func NewWindow(a *App, title string, w, h int) (*Window, error) {
	// No larger than the screen, with room for the panel and the title bar.
	w, h = min(w, max(200, a.ScreenW-8)), min(h, max(200, a.ScreenH-76))
	if a.wmBase == 0 {
		return nil, errors.New("wayland: the compositor lacks xdg_wm_base")
	}
	c := a.Conn
	win := &Window{Surface: newSurface(a, w, h)}
	win.xdgSurface = c.NewID(func(op uint16, args *Args) {
		if op == 0 { // configure
			c.Request(win.xdgSurface, 4, args.Uint()) // ack_configure
			win.configured = true
			win.dirty = true
		}
	})
	c.Request(a.wmBase, 2, win.xdgSurface, win.ID)
	win.toplevel = c.NewID(func(op uint16, args *Args) {
		switch op {
		case 0: // configure
			nw, nh := int(args.Int()), int(args.Int())
			if nw > 0 && nh > 0 && (nw != win.W || nh != win.H) {
				win.W, win.H = nw, nh
				win.dirty = true
			}
		case 1: // close
			win.closed = true
			if win.Close != nil {
				win.Close()
			}
		}
	})
	c.Request(win.xdgSurface, 1, win.toplevel)
	c.Request(win.toplevel, 2, title)
	c.Request(win.toplevel, 3, "kite."+title)
	if mgr := a.Globals.Bind(c, "zxdg_decoration_manager_v1", 1, nil); mgr != 0 {
		deco := c.NewID(nil)
		c.Request(mgr, 1, deco, win.toplevel)
		c.Request(deco, 1, uint32(2)) // set_mode: server side
	}
	c.Request(win.ID, 6) // commit, with no buffer: asks for the first configure
	return win, c.Roundtrip()
}

// SetTitle changes the window's title.
func (win *Window) SetTitle(title string) {
	win.app.Conn.Request(win.toplevel, 2, title)
}

// Closed says whether the user closed the window.
func (win *Window) Closed() bool { return win.closed }
