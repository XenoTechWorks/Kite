package main

// Painting a laid-out page: backgrounds (colors, gradients, pictures), borders, rounded corners,
// text and its lines, pictures and form controls.

import (
	"image"
	"image/draw"
	"math"
	"strconv"
	"strings"
	"unicode/utf8"

	"kernelproject2/ui"
)

// paintPage draws p's runs, with page point (0, 0) at (offX, offY), within clip.
func paintPage(c ui.Canvas, p *page, offX, offY int, clip image.Rectangle, hover string, focus *field, uiFont *ui.Font) {
	for i := range p.runs {
		r := &p.runs[i]
		x, y := r.x+offX, r.y+offY
		if y > clip.Max.Y || y+r.h < clip.Min.Y || x > clip.Max.X || x+r.w < clip.Min.X {
			continue
		}
		switch r.kind {
		case runBox:
			paintBox(c, r.box, image.Rect(x, y, x+r.w, y+r.h), clip)
		case runImage:
			dst := image.Rect(x, y, x+r.w, y+r.h)
			if r.img == nil {
				c.Blend(dst.Intersect(clip), 0x8a93a3, 30) // still loading
			} else {
				drawScaled(c, r.img, dst, clip)
			}
			if r.st.href != "" && r.st.href == hover {
				c.Blend(dst.Intersect(clip), linkColor, 40)
			}
		case runField:
			drawControl(c, r, x, y, clip, focus, uiFont)
		case runCheck:
			box := image.Rect(x, y, x+r.w, y+r.h)
			if !box.In(clip) {
				continue
			}
			rad := 3
			if r.round {
				rad = r.w / 2
			}
			edge, fill := uint32(0x9aa1ad), uint32(0xffffff)
			if r.checked {
				edge, fill = linkColor, linkColor
			}
			c.RoundRect(box, rad, edge, 255)
			c.RoundRect(box.Inset(1), rad-1, fill, 255)
			if r.checked {
				if r.round {
					c.Circle(float64(x)+float64(r.w)/2, float64(y)+float64(r.h)/2, 3, 0xffffff)
				} else {
					for k := 0; k < 4; k++ {
						c.Fill(image.Rect(x+3+k, y+6+k, x+5+k, y+8+k), 0xffffff)
					}
					for k := 0; k < 6; k++ {
						c.Fill(image.Rect(x+6+k, y+9-k, x+8+k, y+11-k), 0xffffff)
					}
				}
			}
		case runText:
			f := fontFor(r.st)
			if f == nil {
				continue
			}
			base := r.base + offY
			if base-int(r.st.size) < clip.Min.Y || base > clip.Max.Y+int(r.st.size) {
				continue
			}
			a := r.st.alpha
			if a == 0 {
				continue
			}
			sub := clipCanvas(c, clip)
			f.TextAlpha(sub, x, base, r.text, r.st.color, a)
			if r.st.bold {
				f.TextAlpha(sub, x+1, base, r.text, r.st.color, a) // faux bold
			}
			lead := 0
			if strings.HasPrefix(r.text, " ") && !r.joined {
				lead = f.Width(" ")
			}
			thick := max(1, int(r.st.size/14))
			if r.st.underline {
				c.Blend(image.Rect(x+lead, base+2, x+r.w, base+2+thick).Intersect(clip), r.st.color, uint32(a))
			}
			if r.st.strike {
				mid := base - int(r.st.size*0.3)
				c.Blend(image.Rect(x+lead, mid, x+r.w, mid+thick).Intersect(clip), r.st.color, uint32(a))
			}
			if r.st.href != "" && r.st.href == hover {
				c.Blend(image.Rect(x+lead, base-int(r.st.size), x+r.w, base+4).Intersect(clip), linkColor, 30)
			}
		}
	}
}

// clipCanvas is the part of c inside clip (text drawn on it can't spill out).
func clipCanvas(c ui.Canvas, clip image.Rectangle) draw.Image {
	return clipped{c, clip.Intersect(c.Bounds())}
}

type clipped struct {
	ui.Canvas
	r image.Rectangle
}

func (c clipped) Bounds() image.Rectangle { return c.r }

// paintBox draws a background and borders in r.
func paintBox(c ui.Canvas, p *boxPaint, r image.Rectangle, clip image.Rectangle) {
	if p == nil || r.Empty() {
		return
	}
	rad := min(p.radius, r.Dx()/2, r.Dy()/2)
	uniform := p.bw[0] == p.bw[1] && p.bw[1] == p.bw[2] && p.bw[2] == p.bw[3] &&
		p.bc[0] == p.bc[1] && p.bc[1] == p.bc[2] && p.bc[2] == p.bc[3]
	inner := image.Rect(r.Min.X+p.bw[3], r.Min.Y+p.bw[0], r.Max.X-p.bw[1], r.Max.Y-p.bw[2])
	// The background.
	if p.bgA > 0 {
		if rad > 0 {
			roundRect(c, r, rad, p.bg, uint32(p.bgA), clip)
		} else {
			c.Blend(r.Intersect(clip), p.bg, uint32(p.bgA))
		}
	}
	if p.grad != "" {
		paintGradient(c, p.grad, r, clip, rad)
	}
	if p.pic != nil {
		paintPicture(c, p, r, clip)
	}
	// The borders.
	if p.bw == [4]int{} {
		return
	}
	if rad > 0 && uniform {
		ring(c, r, inner, rad, max(0, rad-p.bw[0]), p.bc[0], uint32(p.ba[0]), clip)
		return
	}
	sidesR := [4]image.Rectangle{
		image.Rect(r.Min.X, r.Min.Y, r.Max.X, r.Min.Y+p.bw[0]),
		image.Rect(r.Max.X-p.bw[1], r.Min.Y, r.Max.X, r.Max.Y),
		image.Rect(r.Min.X, r.Max.Y-p.bw[2], r.Max.X, r.Max.Y),
		image.Rect(r.Min.X, r.Min.Y, r.Min.X+p.bw[3], r.Max.Y),
	}
	for i, s := range sidesR {
		if p.bw[i] > 0 && p.ba[i] > 0 {
			c.Blend(s.Intersect(clip), p.bc[i], uint32(p.ba[i]))
		}
	}
}

// coverage is how much of pixel (x, y) is inside r with corners of radius rad (0..1).
func coverage(r image.Rectangle, rad float64, x, y int) float64 {
	fx, fy := float64(x)+0.5, float64(y)+0.5
	if fx < float64(r.Min.X) || fx > float64(r.Max.X) || fy < float64(r.Min.Y) || fy > float64(r.Max.Y) {
		return 0
	}
	dx, dy := 0.0, 0.0
	if fx < float64(r.Min.X)+rad {
		dx = float64(r.Min.X) + rad - fx
	} else if fx > float64(r.Max.X)-rad {
		dx = fx - (float64(r.Max.X) - rad)
	}
	if fy < float64(r.Min.Y)+rad {
		dy = float64(r.Min.Y) + rad - fy
	} else if fy > float64(r.Max.Y)-rad {
		dy = fy - (float64(r.Max.Y) - rad)
	}
	if dx > 0 && dy > 0 {
		d := math.Sqrt(dx*dx+dy*dy) - rad
		if d >= 0.5 {
			return 0
		}
		if d > -0.5 {
			return 0.5 - d
		}
	}
	return 1
}

func blendPx(c ui.Canvas, x, y int, rgb uint32, a float64) {
	if a <= 0 {
		return
	}
	i := y*c.W + x
	dst := c.Pix[i]
	al := uint32(math.Min(255, a*255))
	inv := 255 - al
	rr := ((rgb>>16)&0xff*al + (dst>>16)&0xff*inv) / 255
	gg := ((rgb>>8)&0xff*al + (dst>>8)&0xff*inv) / 255
	bb := (rgb&0xff*al + dst&0xff*inv) / 255
	c.Pix[i] = 0xff000000 | rr<<16 | gg<<8 | bb
}

func roundRect(c ui.Canvas, r image.Rectangle, rad int, rgb, alpha uint32, clip image.Rectangle) {
	area := r.Intersect(clip).Intersect(c.Bounds())
	fr := float64(rad)
	for y := area.Min.Y; y < area.Max.Y; y++ {
		for x := area.Min.X; x < area.Max.X; x++ {
			blendPx(c, x, y, rgb, coverage(r, fr, x, y)*float64(alpha)/255)
		}
	}
}

func ring(c ui.Canvas, outer, inner image.Rectangle, r1, r2 int, rgb, alpha uint32, clip image.Rectangle) {
	area := outer.Intersect(clip).Intersect(c.Bounds())
	for y := area.Min.Y; y < area.Max.Y; y++ {
		for x := area.Min.X; x < area.Max.X; x++ {
			a := coverage(outer, float64(r1), x, y) - coverage(inner, float64(r2), x, y)
			blendPx(c, x, y, rgb, a*float64(alpha)/255)
		}
	}
}

// ---- gradients ----

type stop struct {
	at    float64 // 0..1, or -1: spaced evenly
	color uint32
	alpha float64
}

func paintGradient(c ui.Canvas, g string, r image.Rectangle, clip image.Rectangle, rad int) {
	open := strings.IndexByte(g, '(')
	if open < 0 {
		return
	}
	kind := g[:open]
	kind = kind[strings.LastIndexAny(kind, " ,")+1:]
	body := g[open+1:]
	if k := strings.LastIndexByte(body, ')'); k >= 0 {
		body = body[:k]
	}
	args := splitTop(body, ',')
	if len(args) < 2 {
		return
	}
	angle := 180.0 // to bottom
	first := strings.TrimSpace(args[0])
	radial := strings.Contains(kind, "radial")
	if !radial {
		switch {
		case strings.HasSuffix(first, "deg"):
			angle, _ = strconv.ParseFloat(strings.TrimSuffix(first, "deg"), 64)
			args = args[1:]
		case strings.HasSuffix(first, "turn"):
			t, _ := strconv.ParseFloat(strings.TrimSuffix(first, "turn"), 64)
			angle = t * 360
			args = args[1:]
		case strings.HasPrefix(first, "to "):
			m := map[string]float64{"to top": 0, "to right": 90, "to bottom": 180, "to left": 270,
				"to top right": 45, "to right top": 45, "to bottom right": 135, "to right bottom": 135,
				"to bottom left": 225, "to left bottom": 225, "to top left": 315, "to left top": 315}
			if a, ok := m[first]; ok {
				angle = a
			}
			args = args[1:]
		}
	} else if _, _, ok := parseColor(strings.Fields(first)[0], 0, 255); !ok {
		args = args[1:] // its shape and where it is
	}
	var stops []stop
	for _, a := range args {
		f := fields(strings.TrimSpace(a))
		if len(f) == 0 {
			continue
		}
		col, al, ok := parseColor(f[0], textColor, 255)
		if !ok {
			continue
		}
		s := stop{at: -1, color: col, alpha: float64(al) / 255}
		if len(f) > 1 && strings.HasSuffix(f[1], "%") {
			v, _ := strconv.ParseFloat(strings.TrimSuffix(f[1], "%"), 64)
			s.at = v / 100
		}
		stops = append(stops, s)
	}
	if len(stops) == 0 {
		return
	}
	if len(stops) == 1 {
		stops = append(stops, stops[0])
	}
	if stops[0].at < 0 {
		stops[0].at = 0
	}
	if stops[len(stops)-1].at < 0 {
		stops[len(stops)-1].at = 1
	}
	for i := 1; i < len(stops); i++ {
		if stops[i].at < 0 {
			j := i
			for stops[j].at < 0 {
				j++
			}
			for k := i; k < j; k++ {
				stops[k].at = stops[i-1].at + (stops[j].at-stops[i-1].at)*float64(k-i+1)/float64(j-i+1)
			}
		}
		stops[i].at = math.Max(stops[i].at, stops[i-1].at)
	}
	a := angle * math.Pi / 180
	dx, dy := math.Sin(a), -math.Cos(a)
	w, h := float64(r.Dx()), float64(r.Dy())
	length := math.Abs(w*dx) + math.Abs(h*dy)
	cx, cy := float64(r.Min.X)+w/2, float64(r.Min.Y)+h/2
	area := r.Intersect(clip).Intersect(c.Bounds())
	fr := float64(rad)
	for y := area.Min.Y; y < area.Max.Y; y++ {
		for x := area.Min.X; x < area.Max.X; x++ {
			var t float64
			px, py := float64(x)+0.5-cx, float64(y)+0.5-cy
			if radial {
				t = math.Hypot(px/(w/2), py/(h/2)) / math.Sqrt2
			} else {
				t = (px*dx+py*dy)/length + 0.5
			}
			col, al := stopColor(stops, t)
			cov := 1.0
			if rad > 0 {
				cov = coverage(r, fr, x, y)
			}
			blendPx(c, x, y, col, al*cov)
		}
	}
}

func stopColor(stops []stop, t float64) (uint32, float64) {
	if t <= stops[0].at {
		return stops[0].color, stops[0].alpha
	}
	for i := 1; i < len(stops); i++ {
		if t <= stops[i].at {
			a, b := stops[i-1], stops[i]
			f := 0.0
			if b.at > a.at {
				f = (t - a.at) / (b.at - a.at)
			}
			mixc := func(sh uint) uint32 {
				x, y := float64(a.color>>sh&0xff), float64(b.color>>sh&0xff)
				return uint32(x+(y-x)*f) << sh
			}
			return mixc(16) | mixc(8) | mixc(0), a.alpha + (b.alpha-a.alpha)*f
		}
	}
	l := stops[len(stops)-1]
	return l.color, l.alpha
}

// ---- background pictures ----

func paintPicture(c ui.Canvas, p *boxPaint, r image.Rectangle, clip image.Rectangle) {
	b := p.pic.Bounds()
	if b.Dx() == 0 || b.Dy() == 0 {
		return
	}
	nw, nh := float64(b.Dx()), float64(b.Dy())
	w, h := nw, nh
	bw, bh := float64(r.Dx()), float64(r.Dy())
	switch f := fields(p.size); {
	case p.size == "cover":
		s := math.Max(bw/nw, bh/nh)
		w, h = nw*s, nh*s
	case p.size == "contain":
		s := math.Min(bw/nw, bh/nh)
		w, h = nw*s, nh*s
	case len(f) >= 1:
		dim := func(v string, base float64) float64 {
			if strings.HasSuffix(v, "%") {
				x, _ := strconv.ParseFloat(strings.TrimSuffix(v, "%"), 64)
				return base * x / 100
			}
			if l, ok := parseLength(v, 16, cssEnv{vw: 1000, vh: 700, root: 16}); ok && !l.auto {
				return l.px
			}
			return -1
		}
		ww := dim(f[0], bw)
		hh := -1.0
		if len(f) > 1 {
			hh = dim(f[1], bh)
		}
		switch {
		case ww > 0 && hh > 0:
			w, h = ww, hh
		case ww > 0:
			w, h = ww, nh*ww/nw
		case hh > 0:
			w, h = nw*hh/nh, hh
		}
	}
	if w < 1 || h < 1 {
		return
	}
	// Where: keywords or percentages (the default is the top left; "center" is common).
	px, py := 0.0, 0.0
	pos := strings.Fields(p.pos)
	for i, v := range pos {
		switch v {
		case "center":
			if len(pos) == 1 {
				px, py = 0.5, 0.5
			} else if i == 0 {
				px = 0.5
			} else {
				py = 0.5
			}
		case "right":
			px = 1
		case "left":
			px = 0
		case "top":
			py = 0
		case "bottom":
			py = 1
		default:
			if strings.HasSuffix(v, "%") {
				f, _ := strconv.ParseFloat(strings.TrimSuffix(v, "%"), 64)
				if i == 0 {
					px = f / 100
				} else {
					py = f / 100
				}
			}
		}
	}
	ox := float64(r.Min.X) + (bw-w)*px
	oy := float64(r.Min.Y) + (bh-h)*py
	iw, ih := int(math.Round(w)), int(math.Round(h))
	scaled := p.pic
	if iw != b.Dx() || ih != b.Dy() {
		if sv, ok := p.pic.(*svgImage); ok {
			scaled = sv.render(iw, ih)
		}
	}
	area := r.Intersect(clip)
	place := func(x, y int) {
		dst := image.Rect(x, y, x+iw, y+ih)
		drawScaled(c, scaled, dst, area)
	}
	if !p.repeat || p.size == "cover" {
		place(int(ox), int(oy))
		return
	}
	// Tiles, from the placed one outwards, over the whole box.
	sx := int(ox) - ((int(ox)-r.Min.X+iw-1)/iw)*iw
	sy := int(oy) - ((int(oy)-r.Min.Y+ih-1)/ih)*ih
	count := 0
	for y := sy; y < r.Max.Y; y += ih {
		for x := sx; x < r.Max.X; x += iw {
			if image.Rect(x, y, x+iw, y+ih).Overlaps(area) {
				place(x, y)
			}
			count++
			if count > 4000 {
				return
			}
		}
	}
}

// ---- form controls ----

func drawControl(c ui.Canvas, r *run, x, y int, clip image.Rectangle, focus *field, font *ui.Font) {
	box := image.Rect(x, y, x+r.w, y+r.h)
	if !box.Overlaps(clip) || font == nil {
		return
	}
	edge := uint32(0xb8bec8)
	if r.fld == focus {
		edge = fieldEdit
	}
	roundRect(c, box, 5, edge, 255, clip)
	roundRect(c, box.Inset(1), 4, paper, 255, clip)
	text, col := r.fld.value, uint32(textColor)
	if r.fld.password {
		text = strings.Repeat("•", utf8.RuneCountInString(text))
	}
	if text == "" && r.fld != focus {
		text, col = r.fld.placeholder, dimColor
	}
	if r.fld.kind == fieldSelect {
		// A dropdown: its choice, and a little arrow drawn at the right.
		text = r.fld.placeholder
		ax, ay := x+r.w-16, y+r.h/2-2
		for i := 0; i < 4; i++ {
			c.Fill(image.Rect(ax-3+i, ay+i, ax+4-i, ay+i+1).Intersect(clip), dimColor)
		}
	}
	shown := text
	for font.Width(shown) > r.w-18 && len(shown) > 0 {
		_, n := utf8.DecodeRuneInString(shown)
		shown = shown[n:]
	}
	tw := font.TextAlpha(clipCanvas(c, clip.Intersect(box)), x+8, y+r.h/2+5, shown, col, 255)
	if r.fld == focus {
		c.Fill(image.Rect(x+9+tw, y+7, x+10+tw, y+r.h-7).Intersect(clip), textColor)
	}
}

// drawScaled draws img into dst (nearest neighbour), clipped to clip.
func drawScaled(c ui.Canvas, img image.Image, dst, clip image.Rectangle) {
	sb := img.Bounds()
	area := dst.Intersect(clip).Intersect(c.Bounds())
	if area.Empty() {
		return
	}
	if dst.Dx() == sb.Dx() && dst.Dy() == sb.Dy() {
		draw.Draw(c, area, img, sb.Min.Add(area.Min.Sub(dst.Min)), draw.Over)
		return
	}
	for y := area.Min.Y; y < area.Max.Y; y++ {
		sy := sb.Min.Y + (y-dst.Min.Y)*sb.Dy()/dst.Dy()
		for x := area.Min.X; x < area.Max.X; x++ {
			sx := sb.Min.X + (x-dst.Min.X)*sb.Dx()/dst.Dx()
			r, g, b, a := img.At(sx, sy).RGBA()
			if a == 0 {
				continue
			}
			if a == 0xffff {
				c.Pix[y*c.W+x] = 0xff000000 | (r>>8)<<16 | (g>>8)<<8 | b>>8
				continue
			}
			// Premultiplied over what's there.
			dstp := c.Pix[y*c.W+x]
			inv := 0xffff - a
			rr := (r + uint32(dstp>>16&0xff)*0x101*inv/0xffff) >> 8
			gg := (g + uint32(dstp>>8&0xff)*0x101*inv/0xffff) >> 8
			bb := (b + uint32(dstp&0xff)*0x101*inv/0xffff) >> 8
			c.Pix[y*c.W+x] = 0xff000000 | rr<<16 | gg<<8 | bb
		}
	}
}
