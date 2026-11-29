package wayland

// Globals are the interfaces the compositor offers: name and version, by interface.
type Globals map[string]struct{ Name, Version uint32 }

// GetGlobals asks the compositor what it offers.
func GetGlobals(c *Conn) (Globals, error) {
	g := Globals{}
	reg := c.NewID(func(op uint16, a *Args) {
		if op == 0 {
			name, iface, version := a.Uint(), a.String(), a.Uint()
			g[iface] = struct{ Name, Version uint32 }{name, version}
		}
	})
	c.Request(1, 1, reg) // wl_display.get_registry
	if err := c.Roundtrip(); err != nil {
		return nil, err
	}
	g["__registry"] = struct{ Name, Version uint32 }{reg, 0}
	return g, nil
}

// Bind makes an object for a global, at most at version `want`. Zero if it isn't offered.
func (g Globals) Bind(c *Conn, iface string, want uint32, h Handler) uint32 {
	info, ok := g[iface]
	if !ok {
		return 0
	}
	v := min(info.Version, want)
	id := c.NewID(h)
	c.Request(g["__registry"].Name, 0, info.Name, iface, v, id) // wl_registry.bind
	return id
}
