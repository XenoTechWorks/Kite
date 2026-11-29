// sketch: a tiny drawing app in Go, the first Go program for Lumen. Click (or drag) to draw dots;
// r, g, b, w pick the color, c clears, q or the × quits.
package main

import (
	"fmt"
	"os"

	"kernelproject2/wayland"
)

type dot struct {
	x, y  int
	color uint32
}

func main() {
	a, err := wayland.NewApp()
	if err != nil {
		fmt.Fprintln(os.Stderr, "sketch:", err)
		os.Exit(1)
	}
	win, err := wayland.NewWindow(a, "Sketch", 640, 420)
	if err != nil {
		fmt.Fprintln(os.Stderr, "sketch:", err)
		os.Exit(1)
	}
	win.Close = a.Quit

	var dots []dot
	color := uint32(0xff4ea1ff)
	down := false
	win.Draw = func(px []uint32, w, h int) {
		// A soft paper background, a toolbar strip showing the color, then the dots.
		for y := 0; y < h; y++ {
			shade := uint32(0xf6 - y*10/max(h, 1))
			row := 0xff000000 | shade<<16 | shade<<8 | (shade + 2)
			for x := 0; x < w; x++ {
				px[y*w+x] = row
			}
		}
		for y := 0; y < min(36, h); y++ {
			for x := 0; x < w; x++ {
				px[y*w+x] = 0xff2b2f38
			}
		}
		fillCircle(px, w, h, 22, 18, 10, color)
		for i, col := range []uint32{0xffe5534b, 0xff57c27a, 0xff4ea1ff, 0xff20232a} {
			fillCircle(px, w, h, 60+i*28, 18, 7, col)
		}
		for _, d := range dots {
			fillCircle(px, w, h, d.x, d.y, 6, d.color)
		}
	}
	win.Pointer = func(x, y float64, button uint32, pressed bool) {
		if button == wayland.ButtonLeft {
			down = pressed
		}
		if !down {
			return
		}
		ix, iy := int(x), int(y)
		if iy < 36 { // the palette
			for i, col := range []uint32{0xffe5534b, 0xff57c27a, 0xff4ea1ff, 0xff20232a} {
				if (ix-(60+i*28))*(ix-(60+i*28))+(iy-18)*(iy-18) <= 100 {
					color = col
				}
			}
		} else {
			dots = append(dots, dot{ix, iy, color})
		}
		win.Redraw()
	}
	win.Key = func(code uint32, pressed, shift, ctrl bool) {
		if !pressed {
			return
		}
		switch wayland.KeyChar(code, false) {
		case 'r':
			color = 0xffe5534b
		case 'g':
			color = 0xff57c27a
		case 'b':
			color = 0xff4ea1ff
		case 'w':
			color = 0xff20232a
		case 'c':
			dots = nil
		case 'q':
			a.Quit()
		}
		win.Redraw()
	}
	if err := a.Run(); err != nil {
		fmt.Fprintln(os.Stderr, "sketch:", err)
		os.Exit(1)
	}
}

func fillCircle(px []uint32, w, h, cx, cy, r int, color uint32) {
	for y := max(0, cy-r); y <= min(h-1, cy+r); y++ {
		for x := max(0, cx-r); x <= min(w-1, cx+r); x++ {
			if (x-cx)*(x-cx)+(y-cy)*(y-cy) <= r*r {
				px[y*w+x] = color
			}
		}
	}
}
