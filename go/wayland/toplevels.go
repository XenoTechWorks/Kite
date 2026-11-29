package wayland

// Toplevel is another program's window, as a panel sees it (zwlr_foreign_toplevel_handle_v1).
type Toplevel struct {
	m                               *Toplevels
	id                              uint32
	Title, AppID                    string
	Maximized, Minimized, Activated bool
}

// Toplevels is the list of every window (zwlr_foreign_toplevel_manager_v1), in the order they
// opened.
type Toplevels struct {
	app  *App
	List []*Toplevel
	// Changed: a window opened, closed, or changed its title or state.
	Changed func()
}

// WatchToplevels starts following the windows. Nil if the compositor can't tell.
func WatchToplevels(a *App) *Toplevels {
	t := &Toplevels{app: a}
	c := a.Conn
	mgr := a.Globals.Bind(c, "zwlr_foreign_toplevel_manager_v1", 3, func(op uint16, args *Args) {
		if op == 0 { // toplevel: a new window
			w := &Toplevel{m: t, id: args.Uint()}
			c.SetHandler(w.id, func(op uint16, args *Args) { w.event(op, args) })
			t.List = append(t.List, w)
		}
	})
	if mgr == 0 {
		return nil
	}
	return t
}

func (w *Toplevel) event(op uint16, args *Args) {
	c := w.m.app.Conn
	switch op {
	case 0:
		w.Title = args.String()
	case 1:
		w.AppID = args.String()
	case 4: // state
		states := args.Array()
		w.Maximized, w.Minimized, w.Activated = false, false, false
		for i := 0; i+4 <= len(states); i += 4 {
			switch uint32(states[i]) | uint32(states[i+1])<<8 | uint32(states[i+2])<<16 | uint32(states[i+3])<<24 {
			case 0:
				w.Maximized = true
			case 1:
				w.Minimized = true
			case 2:
				w.Activated = true
			}
		}
	case 5: // done
		if w.m.Changed != nil {
			w.m.Changed()
		}
	case 6: // closed
		for i, x := range w.m.List {
			if x == w {
				w.m.List = append(w.m.List[:i], w.m.List[i+1:]...)
				break
			}
		}
		c.Request(w.id, 7) // destroy
		delete(c.handlers, w.id)
		if w.m.Changed != nil {
			w.m.Changed()
		}
	}
}

// Activate brings the window forward with the keyboard (back from minimized).
func (w *Toplevel) Activate() { w.m.app.Conn.Request(w.id, 4, w.m.app.seat) }

// Minimize hides the window until it's activated.
func (w *Toplevel) Minimize() { w.m.app.Conn.Request(w.id, 2) }

// SetMaximized maximizes the window, or puts it back.
func (w *Toplevel) SetMaximized(on bool) {
	if on {
		w.m.app.Conn.Request(w.id, 0)
	} else {
		w.m.app.Conn.Request(w.id, 1)
	}
}

// Close asks the window's program to close it.
func (w *Toplevel) Close() { w.m.app.Conn.Request(w.id, 5) }
