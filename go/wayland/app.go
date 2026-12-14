package wayland

import (
	"errors"
	"os"
	"syscall"
	"time"
)

// Key states and pointer buttons (Linux's numbers).
const (
	ButtonLeft   = 0x110
	ButtonRight  = 0x111
	ButtonMiddle = 0x112
)

// App is a program's connection to the compositor: the globals it uses, its surfaces, and the
// pointer and keyboard, sent to whichever surface they're over or focused on.
type App struct {
	Conn    *Conn
	Globals Globals

	// ScreenW and ScreenH are the screen's size in pixels.
	ScreenW, ScreenH int

	compositor, shm, wmBase, layerShell, seat uint32

	surfaces              map[uint32]*Surface
	pointerOn, keyboardOn *Surface
	px, py                float64
	shift, ctrl           bool

	// Tick, if set, runs about every TickEvery while the app waits for events.
	Tick      func()
	TickEvery time.Duration
	quit      bool
}

// NewApp connects to the compositor ($WAYLAND_DISPLAY) and binds what apps need.
func NewApp() (*App, error) {
	c, err := Connect()
	if err != nil {
		return nil, err
	}
	g, err := GetGlobals(c)
	if err != nil {
		return nil, err
	}
	a := &App{Conn: c, Globals: g, surfaces: map[uint32]*Surface{}, ScreenW: 1280, ScreenH: 800}
	a.compositor = g.Bind(c, "wl_compositor", 4, nil)
	a.shm = g.Bind(c, "wl_shm", 1, nil)
	a.wmBase = g.Bind(c, "xdg_wm_base", 2, func(op uint16, args *Args) {
		if op == 0 { // ping
			c.Request(a.wmBase, 3, args.Uint())
		}
	})
	a.layerShell = g.Bind(c, "zwlr_layer_shell_v1", 3, nil)
	if a.compositor == 0 || a.shm == 0 {
		return nil, errors.New("wayland: the compositor lacks wl_compositor or wl_shm")
	}
	g.Bind(c, "wl_output", 2, func(op uint16, args *Args) {
		if op == 1 && args.Uint()&1 != 0 { // mode: the current one
			a.ScreenW, a.ScreenH = int(args.Int()), int(args.Int())
		}
	})
	a.bindSeat()
	return a, c.Roundtrip()
}

func (a *App) bindSeat() {
	c := a.Conn
	a.seat = a.Globals.Bind(c, "wl_seat", 5, func(op uint16, args *Args) {
		if op != 0 {
			return
		}
		caps := args.Uint()
		if caps&1 != 0 {
			c.Request(a.seat, 0, c.NewID(a.pointerEvent))
		}
		if caps&2 != 0 {
			c.Request(a.seat, 1, c.NewID(a.keyboardEvent))
		}
	})
}

func (a *App) pointerEvent(op uint16, args *Args) {
	switch op {
	case 0: // enter
		args.Uint()
		a.pointerOn = a.surfaces[args.Uint()]
		a.px, a.py = args.Fixed(), args.Fixed()
		if s := a.pointerOn; s != nil && s.Pointer != nil {
			s.Pointer(a.px, a.py, 0, false)
		}
	case 1: // leave
		if s := a.pointerOn; s != nil && s.Leave != nil {
			s.Leave()
		}
		a.pointerOn = nil
	case 2: // motion
		args.Uint()
		a.px, a.py = args.Fixed(), args.Fixed()
		if s := a.pointerOn; s != nil && s.Pointer != nil {
			s.Pointer(a.px, a.py, 0, false)
		}
	case 3: // button
		args.Uint()
		args.Uint()
		button, state := args.Uint(), args.Uint()
		if s := a.pointerOn; s != nil && s.Pointer != nil {
			s.Pointer(a.px, a.py, button, state == 1)
		}
	case 4: // axis
		args.Uint()
		axis, value := args.Uint(), args.Fixed()
		if s := a.pointerOn; s != nil && s.Scroll != nil && axis == 0 {
			s.Scroll(value)
		}
	}
}

func (a *App) keyboardEvent(op uint16, args *Args) {
	switch op {
	case 0: // keymap: this package reads keys itself (US layout)
		args.Uint()
		if fd := args.Fd(); fd >= 0 {
			syscall.Close(fd)
		}
	case 1: // enter
		args.Uint()
		a.keyboardOn = a.surfaces[args.Uint()]
	case 2: // leave
		if s := a.keyboardOn; s != nil && s.KeyboardLeave != nil {
			s.KeyboardLeave()
		}
		a.keyboardOn = nil
	case 3: // key
		args.Uint()
		args.Uint()
		code, state := args.Uint(), args.Uint()
		if s := a.keyboardOn; s != nil && s.Key != nil {
			s.Key(code, state == 1, a.shift, a.ctrl)
		}
	case 4: // modifiers
		args.Uint()
		mods := args.Uint()
		a.shift, a.ctrl = mods&1 != 0, mods&4 != 0
	}
}

// Quit makes Run return.
func (a *App) Quit() { a.quit = true }

// Run draws what changed and handles events, until Quit or the connection fails.
func (a *App) Run() error {
	next := time.Now().Add(a.TickEvery)
	for !a.quit {
		for _, s := range a.surfaces {
			if s.configured && s.dirty {
				if err := s.present(); err != nil {
					return err
				}
			}
		}
		if a.quit {
			break
		}
		var deadline time.Time
		if a.Tick != nil && a.TickEvery > 0 {
			deadline = next
		}
		timedOut, err := a.Conn.DispatchUntil(deadline)
		if err != nil {
			return err
		}
		if timedOut || (!deadline.IsZero() && time.Now().After(deadline)) {
			a.Tick()
			next = time.Now().Add(a.TickEvery)
		}
	}
	return a.Conn.Flush()
}

// Exists says whether a file exists (for apps that look for programs or icons).
func Exists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}
