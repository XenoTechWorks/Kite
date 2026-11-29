package wayland

import (
	"syscall"
	"unsafe"
)

// Surface is something on screen drawn in shared memory: a window (window.go) or a layer
// surface (layer.go). Set the callbacks before it's first configured.
type Surface struct {
	app        *App
	ID         uint32
	W, H       int
	buffers    [2]*buffer
	configured bool
	dirty      bool
	destroyed  bool

	// Draw paints it: pixels are 0xAARRGGBB (alpha premultiplied), w x h, row after row.
	Draw func(pixels []uint32, w, h int)
	// Pointer: x, y on the surface; button 0 for motion, else pressed or released.
	Pointer func(x, y float64, button uint32, pressed bool)
	// Leave: the pointer left it.
	Leave func()
	// Scroll: the wheel turned; down is positive (about 10 per notch).
	Scroll func(dy float64)
	// Key: an evdev key code, pressed or released, and the shift/ctrl state.
	Key func(code uint32, pressed bool, shift, ctrl bool)
	// KeyboardLeave: it lost the keyboard.
	KeyboardLeave func()
}

func newSurface(a *App, w, h int) *Surface {
	s := &Surface{app: a, W: w, H: h}
	s.ID = a.Conn.NewID(nil)
	a.Conn.Request(a.compositor, 0, s.ID) // create_surface
	a.surfaces[s.ID] = s
	return s
}

// Redraw asks for it to be drawn again soon.
func (s *Surface) Redraw() { s.dirty = true }

// destroy lets go of the surface and its buffers.
func (s *Surface) destroy() {
	if s.destroyed {
		return
	}
	s.destroyed = true
	c := s.app.Conn
	for _, b := range s.buffers {
		if b != nil {
			b.destroy(c)
		}
	}
	c.Request(s.ID, 0) // wl_surface.destroy
	delete(s.app.surfaces, s.ID)
	if s.app.pointerOn == s {
		s.app.pointerOn = nil
	}
	if s.app.keyboardOn == s {
		s.app.keyboardOn = nil
	}
}

func (s *Surface) present() error {
	b, err := s.freeBuffer()
	if err != nil {
		return err
	}
	if b == nil {
		return nil // both are with the compositor; draw when one comes back
	}
	s.dirty = false
	if s.Draw != nil {
		s.Draw(b.pixels, b.w, b.h)
	}
	b.busy = true
	c := s.app.Conn
	c.Request(s.ID, 1, b.id, int32(0), int32(0))     // attach
	c.Request(s.ID, 9, int32(0), int32(0), b.w, b.h) // damage_buffer
	c.Request(s.ID, 6)                               // commit
	return c.Flush()
}

type buffer struct {
	id     uint32
	pool   uint32
	fd     int
	mem    []byte
	pixels []uint32
	w, h   int
	busy   bool
}

// freeBuffer gives a buffer of the surface's size the compositor isn't reading.
func (s *Surface) freeBuffer() (*buffer, error) {
	for i, b := range s.buffers {
		if b != nil && (b.w != s.W || b.h != s.H) && !b.busy {
			b.destroy(s.app.Conn)
			s.buffers[i] = nil
		}
	}
	for i, b := range s.buffers {
		if b == nil {
			nb, err := s.newBuffer(s.W, s.H)
			if err != nil {
				return nil, err
			}
			s.buffers[i] = nb
			return nb, nil
		}
		if !b.busy && b.w == s.W && b.h == s.H {
			return b, nil
		}
	}
	return nil, nil
}

func (s *Surface) newBuffer(w, h int) (*buffer, error) {
	c := s.app.Conn
	size := w * h * 4
	name, _ := syscall.BytePtrFromString("wl-buffer")
	r, _, errno := syscall.Syscall(319, uintptr(unsafe.Pointer(name)), 1, 0) // memfd_create(name, MFD_CLOEXEC)
	if errno != 0 {
		return nil, errno
	}
	fd := int(r)
	if err := syscall.Ftruncate(fd, int64(size)); err != nil {
		syscall.Close(fd)
		return nil, err
	}
	mem, err := syscall.Mmap(fd, 0, size, syscall.PROT_READ|syscall.PROT_WRITE, syscall.MAP_SHARED)
	if err != nil {
		syscall.Close(fd)
		return nil, err
	}
	b := &buffer{fd: fd, mem: mem, w: w, h: h}
	b.pixels = unsafe.Slice((*uint32)(unsafe.Pointer(&mem[0])), w*h)
	b.pool = c.NewID(nil)
	c.Request(s.app.shm, 0, b.pool, Fd(fd), size)
	b.id = c.NewID(func(op uint16, a *Args) {
		if op == 0 { // release
			b.busy = false
		}
	})
	c.Request(b.pool, 0, b.id, int32(0), w, h, w*4, uint32(0)) // create_buffer, ARGB8888
	return b, nil
}

func (b *buffer) destroy(c *Conn) {
	c.Request(b.id, 0)
	c.Request(b.pool, 1)
	syscall.Munmap(b.mem)
	syscall.Close(b.fd)
}

// KeyChar is the character an evdev key makes on a US keyboard (0 if none).
func KeyChar(code uint32, shift bool) rune {
	const lower = "\x00\x1b1234567890-=\b\tqwertyuiop[]\r\x00asdfghjkl;'`\x00\\zxcvbnm,./\x00*\x00 "
	const upper = "\x00\x1b!@#$%^&*()_+\b\tQWERTYUIOP{}\r\x00ASDFGHJKL:\"~\x00|ZXCVBNM<>?\x00*\x00 "
	if int(code) >= len(lower) {
		return 0
	}
	if shift {
		return rune(upper[code])
	}
	return rune(lower[code])
}

// Evdev codes of keys.
const (
	KeyEsc       = 1
	KeyBackspace = 14
	KeyTab       = 15
	KeyR         = 19
	KeyEnter     = 28
	KeyL         = 38
	KeyV         = 47
	KeySpace     = 57
	KeyF5        = 63
	KeyF6        = 64
	KeyHome      = 102
	KeyUp        = 103
	KeyPageUp    = 104
	KeyLeft      = 105
	KeyRight     = 106
	KeyEnd       = 107
	KeyDown      = 108
	KeyPageDown  = 109
)
