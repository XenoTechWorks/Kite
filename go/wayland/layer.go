package wayland

import "errors"

// Layers (zwlr_layer_shell_v1): under windows (Background, Bottom) or over them (Top, Overlay).
const (
	LayerBackground = 0
	LayerBottom     = 1
	LayerTop        = 2
	LayerOverlay    = 3
)

// Edges a layer surface is fixed to.
const (
	AnchorTop    = 1
	AnchorBottom = 2
	AnchorLeft   = 4
	AnchorRight  = 8
)

// Whether a layer surface takes the keyboard.
const (
	KeyboardNone      = 0
	KeyboardExclusive = 1
	KeyboardOnDemand  = 2
)

// LayerOptions describe a layer surface: a panel, a dock, a menu.
type LayerOptions struct {
	Layer     uint32
	Anchor    uint32
	W, H      int // 0 along an axis it's fixed to both ends of: as long as the screen
	Exclusive int // how much of its edge it keeps windows out of
	Keyboard  uint32
	Margin    [4]int // top, right, bottom, left
	Namespace string
}

// Layer is a surface fixed to edges of the screen.
type Layer struct {
	*Surface
	layerID uint32
	// Closed: the compositor took it away.
	Closed func()
}

// NewLayer makes a layer surface; it shows once drawn.
func NewLayer(a *App, o LayerOptions) (*Layer, error) {
	if a.layerShell == 0 {
		return nil, errors.New("wayland: the compositor lacks zwlr_layer_shell_v1")
	}
	c := a.Conn
	l := &Layer{Surface: newSurface(a, max(o.W, 1), max(o.H, 1))}
	l.layerID = c.NewID(func(op uint16, args *Args) {
		switch op {
		case 0: // configure
			serial, w, h := args.Uint(), int(args.Uint()), int(args.Uint())
			c.Request(l.layerID, 6, serial) // ack_configure
			if w > 0 {
				l.W = w
			}
			if h > 0 {
				l.H = h
			}
			l.configured = true
			l.dirty = true
		case 1: // closed
			if l.Closed != nil {
				l.Closed()
			}
		}
	})
	ns := o.Namespace
	if ns == "" {
		ns = "kernelproject2"
	}
	c.Request(a.layerShell, 0, l.layerID, l.ID, uint32(0), o.Layer, ns)
	c.Request(l.layerID, 0, uint32(o.W), uint32(o.H))
	c.Request(l.layerID, 1, o.Anchor)
	c.Request(l.layerID, 2, o.Exclusive)
	c.Request(l.layerID, 3, o.Margin[0], o.Margin[1], o.Margin[2], o.Margin[3])
	c.Request(l.layerID, 4, o.Keyboard)
	c.Request(l.ID, 6) // commit, with no buffer: asks for the first configure
	return l, c.Flush()
}

// Destroy takes it off the screen for good.
func (l *Layer) Destroy() {
	if l.destroyed {
		return
	}
	l.app.Conn.Request(l.layerID, 7)
	l.Surface.destroy()
	l.app.Conn.Flush()
}
