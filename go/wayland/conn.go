// Package wayland is a small Wayland client in pure Go (no cgo, no libwayland), for
// KernelProject2's compositor Lumen and any other Wayland compositor.
//
// Conn speaks the wire format: messages of 32-bit words over a Unix socket, with open files
// passed alongside (SCM_RIGHTS). Window (window.go) builds a window on top of it.
package wayland

import (
	"encoding/binary"
	"errors"
	"fmt"
	"math"
	"net"
	"os"
	"path/filepath"
	"syscall"
	"time"
)

// Fd is a file descriptor sent with a request.
type Fd int

// Fixed is a wl_fixed: a number in 24.8 fixed point.
type Fixed float64

// Handler gets the events for one object.
type Handler func(opcode uint16, a *Args)

// Conn is a connection to the compositor.
type Conn struct {
	sock     *net.UnixConn
	nextID   uint32
	handlers map[uint32]Handler
	out      []byte
	outFds   []int
	in       []byte
	inFds    []int
	Err      error
}

// Connect opens $XDG_RUNTIME_DIR/$WAYLAND_DISPLAY (wayland-0 if that's unset).
func Connect() (*Conn, error) {
	name := os.Getenv("WAYLAND_DISPLAY")
	if name == "" {
		name = "wayland-0"
	}
	if !filepath.IsAbs(name) {
		dir := os.Getenv("XDG_RUNTIME_DIR")
		if dir == "" {
			return nil, errors.New("wayland: XDG_RUNTIME_DIR is not set")
		}
		name = filepath.Join(dir, name)
	}
	sock, err := net.DialUnix("unix", nil, &net.UnixAddr{Name: name, Net: "unix"})
	if err != nil {
		return nil, err
	}
	c := &Conn{sock: sock, nextID: 2, handlers: map[uint32]Handler{}}
	c.handlers[1] = c.displayEvent
	return c, nil
}

// Close hangs up.
func (c *Conn) Close() error { return c.sock.Close() }

func (c *Conn) displayEvent(op uint16, a *Args) {
	switch op {
	case 0: // error
		obj, code, msg := a.Uint(), a.Uint(), a.String()
		c.Err = fmt.Errorf("wayland: protocol error on object %d (code %d): %s", obj, code, msg)
	case 1: // delete_id
		delete(c.handlers, a.Uint())
	}
}

// NewID gives out an id for a new object, whose events go to h (which may be nil).
func (c *Conn) NewID(h Handler) uint32 {
	id := c.nextID
	c.nextID++
	if h != nil {
		c.handlers[id] = h
	}
	return id
}

// SetHandler changes where an object's events go.
func (c *Conn) SetHandler(id uint32, h Handler) { c.handlers[id] = h }

// Request queues a request. Arguments: uint32, int32, int (as int32), Fixed, string, []byte
// (an array), Fd. Flush sends what's queued.
func (c *Conn) Request(obj uint32, opcode uint16, args ...any) {
	start := len(c.out)
	c.out = binary.LittleEndian.AppendUint32(c.out, obj)
	c.out = binary.LittleEndian.AppendUint32(c.out, 0)
	for _, arg := range args {
		switch v := arg.(type) {
		case uint32:
			c.out = binary.LittleEndian.AppendUint32(c.out, v)
		case int32:
			c.out = binary.LittleEndian.AppendUint32(c.out, uint32(v))
		case int:
			c.out = binary.LittleEndian.AppendUint32(c.out, uint32(int32(v)))
		case Fixed:
			c.out = binary.LittleEndian.AppendUint32(c.out, uint32(int32(math.Round(float64(v)*256))))
		case string:
			c.out = binary.LittleEndian.AppendUint32(c.out, uint32(len(v)+1))
			c.out = append(c.out, v...)
			c.out = append(c.out, 0)
			c.pad()
		case []byte:
			c.out = binary.LittleEndian.AppendUint32(c.out, uint32(len(v)))
			c.out = append(c.out, v...)
			c.pad()
		case Fd:
			c.outFds = append(c.outFds, int(v))
		default:
			panic(fmt.Sprintf("wayland: can't send a %T", arg))
		}
	}
	size := uint32(len(c.out) - start)
	binary.LittleEndian.PutUint32(c.out[start+4:], size<<16|uint32(opcode))
}

func (c *Conn) pad() {
	for len(c.out)%4 != 0 {
		c.out = append(c.out, 0)
	}
}

// Flush sends the queued requests.
func (c *Conn) Flush() error {
	for len(c.out) > 0 {
		var oob []byte
		if len(c.outFds) > 0 {
			oob = syscall.UnixRights(c.outFds...)
		}
		n, _, err := c.sock.WriteMsgUnix(c.out, oob, nil)
		if err != nil {
			return err
		}
		c.outFds = c.outFds[:0]
		c.out = c.out[n:]
	}
	c.out = c.out[:0]
	return nil
}

// Dispatch waits for events and hands each whole one to its object's handler.
func (c *Conn) Dispatch() error {
	_, err := c.DispatchUntil(time.Time{})
	return err
}

// DispatchUntil is Dispatch, giving up at the deadline (zero: never). True if it gave up.
func (c *Conn) DispatchUntil(deadline time.Time) (bool, error) {
	if err := c.Flush(); err != nil {
		return false, err
	}
	c.sock.SetReadDeadline(deadline)
	buf := make([]byte, 65536)
	oob := make([]byte, syscall.CmsgSpace(28*4))
	n, oobn, _, _, err := c.sock.ReadMsgUnix(buf, oob)
	if errors.Is(err, os.ErrDeadlineExceeded) {
		return true, nil
	}
	if err != nil {
		return false, err
	}
	if n == 0 {
		return false, errors.New("wayland: the compositor hung up")
	}
	if oobn > 0 {
		msgs, err := syscall.ParseSocketControlMessage(oob[:oobn])
		if err == nil {
			for _, m := range msgs {
				if fds, err := syscall.ParseUnixRights(&m); err == nil {
					c.inFds = append(c.inFds, fds...)
				}
			}
		}
	}
	c.in = append(c.in, buf[:n]...)
	for len(c.in) >= 8 {
		obj := binary.LittleEndian.Uint32(c.in)
		word := binary.LittleEndian.Uint32(c.in[4:])
		size := int(word >> 16)
		if size < 8 {
			return false, errors.New("wayland: bad message from the compositor")
		}
		if len(c.in) < size {
			break
		}
		body := c.in[8:size]
		if h := c.handlers[obj]; h != nil {
			h(uint16(word), &Args{body: body, conn: c})
		}
		c.in = c.in[size:]
	}
	if len(c.in) == 0 {
		c.in = nil
	}
	return false, c.Err
}

// Roundtrip waits until the compositor has handled everything sent so far.
func (c *Conn) Roundtrip() error {
	done := false
	cb := c.NewID(func(uint16, *Args) { done = true })
	c.Request(1, 0, cb) // wl_display.sync
	for !done {
		if err := c.Dispatch(); err != nil {
			return err
		}
	}
	return nil
}

// Args reads an event's arguments in order.
type Args struct {
	body []byte
	pos  int
	conn *Conn
}

func (a *Args) Uint() uint32 {
	if a.pos+4 > len(a.body) {
		return 0
	}
	v := binary.LittleEndian.Uint32(a.body[a.pos:])
	a.pos += 4
	return v
}

func (a *Args) Int() int32 { return int32(a.Uint()) }

func (a *Args) Fixed() float64 { return float64(a.Int()) / 256 }

func (a *Args) String() string {
	n := int(a.Uint())
	if n == 0 || a.pos+n > len(a.body) {
		return ""
	}
	s := string(a.body[a.pos : a.pos+n-1])
	a.pos += (n + 3) &^ 3
	return s
}

func (a *Args) Array() []byte {
	n := int(a.Uint())
	if a.pos+n > len(a.body) {
		return nil
	}
	b := a.body[a.pos : a.pos+n]
	a.pos += (n + 3) &^ 3
	return b
}

// Fd takes the next file that came with the events (the caller closes it).
func (a *Args) Fd() int {
	c := a.conn
	if len(c.inFds) == 0 {
		return -1
	}
	fd := c.inFds[0]
	c.inFds = c.inFds[1:]
	return fd
}
