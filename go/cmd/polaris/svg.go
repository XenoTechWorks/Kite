package main

// SVG pictures, drawn here: the shapes (path, rect, circle, ellipse, line, polyline, polygon),
// groups and <use>, transforms, fills and strokes, in solid colors. Enough for logos and icons.
// Gradients are drawn as their first color; text, filters and masks aren't drawn.

import (
	"bytes"
	"image"
	"image/color"
	"math"
	"strconv"
	"strings"

	"golang.org/x/image/vector"
	"golang.org/x/net/html"
)

type svgImage struct {
	root    *html.Node
	ids     map[string]*html.Node
	vb      [4]float64 // viewBox
	w, h    float64    // its own size
	current uint32     // currentColor
	cache   *image.RGBA
}

func (s *svgImage) ColorModel() color.Model { return color.RGBAModel }
func (s *svgImage) Bounds() image.Rectangle {
	return image.Rect(0, 0, max(1, int(math.Round(s.w))), max(1, int(math.Round(s.h))))
}
func (s *svgImage) At(x, y int) color.Color {
	if s.cache == nil {
		s.cache = s.render(s.Bounds().Dx(), s.Bounds().Dy())
	}
	return s.cache.At(x, y)
}

func parseSVG(body []byte) *svgImage {
	doc, err := html.Parse(bytes.NewReader(body))
	if err != nil {
		return nil
	}
	var find func(*html.Node) *html.Node
	find = func(n *html.Node) *html.Node {
		if n.Type == html.ElementNode && n.Data == "svg" {
			return n
		}
		for c := n.FirstChild; c != nil; c = c.NextSibling {
			if f := find(c); f != nil {
				return f
			}
		}
		return nil
	}
	root := find(doc)
	if root == nil {
		return nil
	}
	return newSVG(root, textColor)
}

// svgFromNode is an <svg> in a page.
func svgFromNode(n *html.Node, current uint32) *svgImage {
	return newSVG(n, current)
}

func newSVG(root *html.Node, current uint32) *svgImage {
	s := &svgImage{root: root, ids: map[string]*html.Node{}, current: current}
	var index func(*html.Node)
	index = func(n *html.Node) {
		if n.Type == html.ElementNode {
			if id := attr(n, "id"); id != "" {
				s.ids[id] = n
			}
		}
		for c := n.FirstChild; c != nil; c = c.NextSibling {
			index(c)
		}
	}
	index(root)
	vb := numbers(attrAny(root, "viewBox", "viewbox"))
	w, h := svgLen(attr(root, "width")), svgLen(attr(root, "height"))
	if len(vb) == 4 && vb[2] > 0 && vb[3] > 0 {
		s.vb = [4]float64{vb[0], vb[1], vb[2], vb[3]}
		switch {
		case w <= 0 && h <= 0:
			w, h = vb[2], vb[3]
		case w <= 0:
			w = h * vb[2] / vb[3]
		case h <= 0:
			h = w * vb[3] / vb[2]
		}
	} else {
		if w <= 0 {
			w = 300
		}
		if h <= 0 {
			h = 150
		}
		s.vb = [4]float64{0, 0, w, h}
	}
	s.w, s.h = w, h
	return s
}

func attrAny(n *html.Node, keys ...string) string {
	for _, k := range keys {
		if v := attr(n, k); v != "" {
			return v
		}
	}
	return ""
}

func svgLen(v string) float64 {
	v = strings.TrimSpace(v)
	if v == "" || strings.HasSuffix(v, "%") {
		return 0
	}
	l, ok := parseLength(v, 16, cssEnv{vw: 1000, vh: 700, root: 16})
	if !ok || l.auto {
		f, _ := strconv.ParseFloat(v, 64)
		return f
	}
	return l.px
}

func numbers(s string) []float64 {
	var out []float64
	i := 0
	for i < len(s) {
		c := s[i]
		if c == '-' || c == '+' || c == '.' || c >= '0' && c <= '9' {
			j := i + 1
			dot := c == '.'
			for j < len(s) {
				d := s[j]
				if d >= '0' && d <= '9' {
					j++
				} else if d == '.' && !dot {
					dot = true
					j++
				} else if (d == 'e' || d == 'E') && j+1 < len(s) {
					j++
					if s[j] == '-' || s[j] == '+' {
						j++
					}
				} else {
					break
				}
			}
			if f, err := strconv.ParseFloat(s[i:j], 64); err == nil {
				out = append(out, f)
			}
			i = j
			continue
		}
		i++
	}
	return out
}

// ---- transforms ----

type mat [6]float64 // a b c d e f: x' = a x + c y + e, y' = b x + d y + f

var identity = mat{1, 0, 0, 1, 0, 0}

func (m mat) mul(n mat) mat {
	return mat{
		m[0]*n[0] + m[2]*n[1], m[1]*n[0] + m[3]*n[1],
		m[0]*n[2] + m[2]*n[3], m[1]*n[2] + m[3]*n[3],
		m[0]*n[4] + m[2]*n[5] + m[4], m[1]*n[4] + m[3]*n[5] + m[5],
	}
}

func (m mat) apply(x, y float64) (float64, float64) {
	return m[0]*x + m[2]*y + m[4], m[1]*x + m[3]*y + m[5]
}

func (m mat) scale() float64 {
	return math.Sqrt(math.Abs(m[0]*m[3] - m[1]*m[2]))
}

func parseTransform(s string) mat {
	m := identity
	for s != "" {
		open := strings.IndexByte(s, '(')
		close_ := strings.IndexByte(s, ')')
		if open < 0 || close_ < open {
			break
		}
		name := strings.TrimSpace(strings.Trim(s[:open], " ,"))
		a := numbers(s[open+1 : close_])
		s = s[close_+1:]
		var t mat
		switch name {
		case "matrix":
			if len(a) < 6 {
				continue
			}
			t = mat{a[0], a[1], a[2], a[3], a[4], a[5]}
		case "translate":
			if len(a) == 0 {
				continue
			}
			ty := 0.0
			if len(a) > 1 {
				ty = a[1]
			}
			t = mat{1, 0, 0, 1, a[0], ty}
		case "scale":
			if len(a) == 0 {
				continue
			}
			sy := a[0]
			if len(a) > 1 {
				sy = a[1]
			}
			t = mat{a[0], 0, 0, sy, 0, 0}
		case "rotate":
			if len(a) == 0 {
				continue
			}
			r := a[0] * math.Pi / 180
			cs, sn := math.Cos(r), math.Sin(r)
			t = mat{cs, sn, -sn, cs, 0, 0}
			if len(a) >= 3 {
				t = mat{1, 0, 0, 1, a[1], a[2]}.mul(t).mul(mat{1, 0, 0, 1, -a[1], -a[2]})
			}
		case "skewX":
			if len(a) == 0 {
				continue
			}
			t = mat{1, 0, math.Tan(a[0] * math.Pi / 180), 1, 0, 0}
		case "skewY":
			if len(a) == 0 {
				continue
			}
			t = mat{1, math.Tan(a[0] * math.Pi / 180), 0, 1, 0, 0}
		default:
			continue
		}
		m = m.mul(t)
	}
	return m
}

// ---- paint ----

type svgPaint struct {
	fill, stroke     uint32
	fillOn, strokeOn bool
	fillA, strokeA   float64
	width            float64
	opacity          float64
	current          uint32
}

// props reads presentation attributes and style="" (fill: red; stroke-width: 2...).
func props(n *html.Node) map[string]string {
	p := map[string]string{}
	for _, a := range n.Attr {
		p[a.Key] = a.Val
	}
	if s := attr(n, "style"); s != "" {
		for _, d := range parseDecls(s) {
			p[d.prop] = d.val
		}
	}
	return p
}

func (s *svgImage) paintFor(n *html.Node, parent svgPaint) svgPaint {
	p := parent
	pr := props(n)
	if v, ok := pr["color"]; ok {
		if c, _, ok := parseColor(v, p.current, 255); ok {
			p.current = c
		}
	}
	color := func(v string) (uint32, bool, bool) {
		v = strings.TrimSpace(v)
		switch {
		case v == "none" || v == "transparent":
			return 0, false, true
		case strings.HasPrefix(v, "url("):
			// A gradient or pattern: its first stop's color.
			id := strings.TrimPrefix(strings.Trim(strings.TrimSpace(v[4:strings.IndexByte(v, ')')]), `"'`), "#")
			if g := s.ids[id]; g != nil {
				for c := g.FirstChild; c != nil; c = c.NextSibling {
					if c.Data == "stop" {
						sp := props(c)
						if col, _, ok := parseColor(sp["stop-color"], p.current, 255); ok {
							return col, true, true
						}
					}
				}
			}
			return 0x808080, true, true
		}
		c, a, ok := parseColor(v, p.current, 255)
		return c, a > 0, ok
	}
	if v, ok := pr["fill"]; ok {
		if c, on, ok := color(v); ok {
			p.fill, p.fillOn = c, on
		}
	}
	if v, ok := pr["stroke"]; ok {
		if c, on, ok := color(v); ok {
			p.stroke, p.strokeOn = c, on
		}
	}
	num := func(k string, into *float64) {
		if v, ok := pr[k]; ok {
			if f, err := strconv.ParseFloat(strings.TrimSuffix(strings.TrimSpace(v), "px"), 64); err == nil {
				*into = f
			} else if strings.HasSuffix(v, "%") {
				if f, err := strconv.ParseFloat(strings.TrimSuffix(v, "%"), 64); err == nil {
					*into = f / 100
				}
			}
		}
	}
	num("stroke-width", &p.width)
	num("fill-opacity", &p.fillA)
	num("stroke-opacity", &p.strokeA)
	op := 1.0
	num("opacity", &op)
	p.opacity *= op
	return p
}

// render draws the picture at w x h.
func (s *svgImage) render(w, h int) *image.RGBA {
	dst := image.NewRGBA(image.Rect(0, 0, w, h))
	if w <= 0 || h <= 0 {
		return dst
	}
	// viewBox to the picture, keeping its shape, centered (preserveAspectRatio's default).
	sx, sy := float64(w)/s.vb[2], float64(h)/s.vb[3]
	sc := math.Min(sx, sy)
	if strings.Contains(attr(s.root, "preserveaspectratio")+attr(s.root, "preserveAspectRatio"), "none") {
		m := mat{sx, 0, 0, sy, -s.vb[0] * sx, -s.vb[1] * sy}
		s.drawChildren(dst, s.root, m, s.rootPaint(), 0)
		return dst
	}
	ox := (float64(w) - s.vb[2]*sc) / 2
	oy := (float64(h) - s.vb[3]*sc) / 2
	m := mat{sc, 0, 0, sc, ox - s.vb[0]*sc, oy - s.vb[1]*sc}
	s.drawChildren(dst, s.root, m, s.paintFor(s.root, s.rootPaint()), 0)
	return dst
}

func (s *svgImage) rootPaint() svgPaint {
	return svgPaint{fill: 0, fillOn: true, width: 1, opacity: 1, fillA: 1, strokeA: 1, current: s.current}
}

func (s *svgImage) drawChildren(dst *image.RGBA, n *html.Node, m mat, p svgPaint, depth int) {
	for c := n.FirstChild; c != nil; c = c.NextSibling {
		if c.Type == html.ElementNode {
			s.draw(dst, c, m, p, depth)
		}
	}
}

func (s *svgImage) draw(dst *image.RGBA, n *html.Node, m mat, parent svgPaint, depth int) {
	if depth > 24 {
		return
	}
	pr := props(n)
	if pr["display"] == "none" || pr["visibility"] == "hidden" {
		return
	}
	if t := pr["transform"]; t != "" {
		m = m.mul(parseTransform(t))
	}
	p := s.paintFor(n, parent)
	switch n.Data {
	case "defs", "symbol", "clippath", "clipPath", "mask", "lineargradient", "linearGradient", "radialgradient",
		"radialGradient", "pattern", "filter", "marker", "title", "desc", "metadata", "style", "script", "text":
		return
	case "g", "a", "switch":
		s.drawChildren(dst, n, m, p, depth+1)
		return
	case "svg":
		if depth > 0 {
			x, y := svgLen(attr(n, "x")), svgLen(attr(n, "y"))
			s.drawChildren(dst, n, m.mul(mat{1, 0, 0, 1, x, y}), p, depth+1)
		}
		return
	case "use":
		ref := strings.TrimPrefix(attrAny(n, "href", "xlink:href"), "#")
		target := s.ids[ref]
		if target == nil {
			return
		}
		x, y := svgLen(attr(n, "x")), svgLen(attr(n, "y"))
		mm := m.mul(mat{1, 0, 0, 1, x, y})
		if target.Data == "symbol" {
			if vb := numbers(attrAny(target, "viewBox", "viewbox")); len(vb) == 4 && vb[2] > 0 && vb[3] > 0 {
				uw, uh := svgLen(attr(n, "width")), svgLen(attr(n, "height"))
				if uw <= 0 {
					uw = vb[2]
				}
				if uh <= 0 {
					uh = vb[3]
				}
				sc := math.Min(uw/vb[2], uh/vb[3])
				mm = mm.mul(mat{sc, 0, 0, sc, -vb[0] * sc, -vb[1] * sc})
			}
			s.drawChildren(dst, target, mm, s.paintFor(target, p), depth+1)
			return
		}
		s.draw(dst, target, mm, p, depth+1)
		return
	}
	var polys [][][2]float64
	closed := true
	f := func(k string) float64 { return svgLen(pr[k]) }
	switch n.Data {
	case "path":
		polys = flattenPath(pr["d"])
	case "rect":
		x, y, w, h := f("x"), f("y"), f("width"), f("height")
		rx, ry := f("rx"), f("ry")
		if rx == 0 {
			rx = ry
		}
		if ry == 0 {
			ry = rx
		}
		rx, ry = math.Min(rx, w/2), math.Min(ry, h/2)
		if w <= 0 || h <= 0 {
			return
		}
		if rx > 0 {
			polys = flattenPath(rectPath(x, y, w, h, rx, ry))
		} else {
			polys = [][][2]float64{{{x, y}, {x + w, y}, {x + w, y + h}, {x, y + h}}}
		}
	case "circle", "ellipse":
		cx, cy := f("cx"), f("cy")
		rx, ry := f("r"), f("r")
		if n.Data == "ellipse" {
			rx, ry = f("rx"), f("ry")
		}
		if rx <= 0 || ry <= 0 {
			return
		}
		var pts [][2]float64
		steps := 48
		for i := 0; i < steps; i++ {
			a := float64(i) * 2 * math.Pi / float64(steps)
			pts = append(pts, [2]float64{cx + rx*math.Cos(a), cy + ry*math.Sin(a)})
		}
		polys = [][][2]float64{pts}
	case "line":
		polys = [][][2]float64{{{f("x1"), f("y1")}, {f("x2"), f("y2")}}}
		closed = false
		p.fillOn = false
	case "polyline", "polygon":
		v := numbers(pr["points"])
		var pts [][2]float64
		for i := 0; i+1 < len(v); i += 2 {
			pts = append(pts, [2]float64{v[i], v[i+1]})
		}
		polys = [][][2]float64{pts}
		closed = n.Data == "polygon"
	default:
		return
	}
	b := dst.Bounds()
	if p.fillOn && p.fillA > 0 {
		r := vector.NewRasterizer(b.Dx(), b.Dy())
		any := false
		for _, poly := range polys {
			if len(poly) < 3 {
				continue
			}
			x, y := m.apply(poly[0][0], poly[0][1])
			r.MoveTo(float32(x), float32(y))
			for _, pt := range poly[1:] {
				x, y := m.apply(pt[0], pt[1])
				r.LineTo(float32(x), float32(y))
			}
			r.ClosePath()
			any = true
		}
		if any {
			r.Draw(dst, b, image.NewUniform(rgba(p.fill, p.fillA*p.opacity)), image.Point{})
		}
	}
	if p.strokeOn && p.width > 0 && p.strokeA > 0 {
		r := vector.NewRasterizer(b.Dx(), b.Dy())
		hw := math.Max(0.35, p.width*m.scale()/2)
		for pi, poly := range polys {
			pts := make([][2]float64, len(poly))
			for i, pt := range poly {
				x, y := m.apply(pt[0], pt[1])
				pts[i] = [2]float64{x, y}
			}
			isClosed := closed && (n.Data != "path" || pathClosed(pr["d"], pi))
			strokePoly(r, pts, hw, isClosed)
		}
		r.Draw(dst, b, image.NewUniform(rgba(p.stroke, p.strokeA*p.opacity)), image.Point{})
	}
}

func rgba(c uint32, a float64) color.Color {
	a = math.Max(0, math.Min(1, a))
	return color.NRGBA{uint8(c >> 16), uint8(c >> 8), uint8(c), uint8(a * 255)}
}

func rectPath(x, y, w, h, rx, ry float64) string {
	f := func(v float64) string { return strconv.FormatFloat(v, 'f', 3, 64) }
	return "M" + f(x+rx) + "," + f(y) + " H" + f(x+w-rx) + " A" + f(rx) + "," + f(ry) + " 0 0 1 " + f(x+w) + "," + f(y+ry) +
		" V" + f(y+h-ry) + " A" + f(rx) + "," + f(ry) + " 0 0 1 " + f(x+w-rx) + "," + f(y+h) +
		" H" + f(x+rx) + " A" + f(rx) + "," + f(ry) + " 0 0 1 " + f(x) + "," + f(y+h-ry) +
		" V" + f(y+ry) + " A" + f(rx) + "," + f(ry) + " 0 0 1 " + f(x+rx) + "," + f(y) + " Z"
}

// pathClosed says whether the path's i-th subpath ends with Z.
func pathClosed(d string, i int) bool {
	k := 0
	closed := false
	for j := 0; j < len(d); j++ {
		switch d[j] {
		case 'M', 'm':
			if j > 0 {
				if k == i {
					return closed
				}
				k++
			}
			closed = false
		case 'Z', 'z':
			closed = true
		}
	}
	return closed
}

// strokePoly adds a line of half-width hw along pts (each piece a quad, joins rounded).
func strokePoly(r *vector.Rasterizer, pts [][2]float64, hw float64, closed bool) {
	n := len(pts)
	if n == 0 {
		return
	}
	disc := func(x, y float64) {
		steps := 12
		r.MoveTo(float32(x+hw), float32(y))
		for i := 1; i < steps; i++ {
			a := float64(i) * 2 * math.Pi / float64(steps)
			r.LineTo(float32(x+hw*math.Cos(a)), float32(y-hw*math.Sin(a))) // the quads' way round
		}
		r.ClosePath()
	}
	seg := func(a, b [2]float64) {
		dx, dy := b[0]-a[0], b[1]-a[1]
		l := math.Hypot(dx, dy)
		if l == 0 {
			return
		}
		nx, ny := -dy/l*hw, dx/l*hw
		// Always the same way round, so overlapping pieces add up rather than cancel.
		r.MoveTo(float32(a[0]+nx), float32(a[1]+ny))
		r.LineTo(float32(b[0]+nx), float32(b[1]+ny))
		r.LineTo(float32(b[0]-nx), float32(b[1]-ny))
		r.LineTo(float32(a[0]-nx), float32(a[1]-ny))
		r.ClosePath()
	}
	for i := 0; i+1 < n; i++ {
		seg(pts[i], pts[i+1])
	}
	if closed && n > 2 {
		seg(pts[n-1], pts[0])
	}
	if hw > 0.9 {
		for i, pt := range pts {
			if i%2 == 0 || i == n-1 || n < 40 {
				disc(pt[0], pt[1])
			}
		}
	}
}

// flattenPath turns SVG path data into polygons (curves cut into short lines).
func flattenPath(d string) [][][2]float64 {
	var polys [][][2]float64
	var cur [][2]float64
	var x, y, sx, sy float64
	var lcx, lcy float64 // last control point, for S and T
	var lastCmd byte
	i := 0
	nextNums := func(count int) ([]float64, bool) {
		out := make([]float64, 0, count)
		for len(out) < count {
			for i < len(d) && (d[i] == ' ' || d[i] == ',' || d[i] == '\n' || d[i] == '\t' || d[i] == '\r') {
				i++
			}
			if i >= len(d) {
				return out, false
			}
			c := d[i]
			if !(c == '-' || c == '+' || c == '.' || c >= '0' && c <= '9') {
				return out, false
			}
			j := i + 1
			dot := c == '.'
			for j < len(d) {
				e := d[j]
				if e >= '0' && e <= '9' {
					j++
				} else if e == '.' && !dot {
					dot = true
					j++
				} else if (e == 'e' || e == 'E') && j+1 < len(d) && (d[j+1] == '-' || d[j+1] == '+' || d[j+1] >= '0' && d[j+1] <= '9') {
					j += 2
				} else {
					break
				}
			}
			f, err := strconv.ParseFloat(d[i:j], 64)
			if err != nil {
				return out, false
			}
			out = append(out, f)
			i = j
		}
		return out, true
	}
	// An arc's flag is one digit, which may run into the next number ("a1 1 0 01.5 2").
	nextFlag := func() (float64, bool) {
		for i < len(d) && (d[i] == ' ' || d[i] == ',' || d[i] == '\n' || d[i] == '\t') {
			i++
		}
		if i < len(d) && (d[i] == '0' || d[i] == '1') {
			i++
			return float64(d[i-1] - '0'), true
		}
		return 0, false
	}
	flush := func() {
		if len(cur) > 1 {
			polys = append(polys, cur)
		}
		cur = nil
	}
	lineTo := func(nx, ny float64) {
		if cur == nil {
			cur = [][2]float64{{x, y}}
		}
		cur = append(cur, [2]float64{nx, ny})
		x, y = nx, ny
	}
	cubic := func(x1, y1, x2, y2, x3, y3 float64) {
		x0, y0 := x, y
		steps := curveSteps(x0, y0, x1, y1, x2, y2, x3, y3)
		for k := 1; k <= steps; k++ {
			t := float64(k) / float64(steps)
			u := 1 - t
			px := u*u*u*x0 + 3*u*u*t*x1 + 3*u*t*t*x2 + t*t*t*x3
			py := u*u*u*y0 + 3*u*u*t*y1 + 3*u*t*t*y2 + t*t*t*y3
			lineTo(px, py)
		}
		lcx, lcy = x2, y2
	}
	quad := func(x1, y1, x2, y2 float64) {
		x0, y0 := x, y
		steps := curveSteps(x0, y0, x1, y1, x1, y1, x2, y2)
		for k := 1; k <= steps; k++ {
			t := float64(k) / float64(steps)
			u := 1 - t
			lineTo(u*u*x0+2*u*t*x1+t*t*x2, u*u*y0+2*u*t*y1+t*t*y2)
		}
		lcx, lcy = x1, y1
	}
	for i < len(d) {
		for i < len(d) && (d[i] == ' ' || d[i] == ',' || d[i] == '\n' || d[i] == '\t' || d[i] == '\r') {
			i++
		}
		if i >= len(d) {
			break
		}
		cmd := d[i]
		if (cmd >= 'a' && cmd <= 'z' || cmd >= 'A' && cmd <= 'Z') && cmd != 'e' && cmd != 'E' {
			i++
		} else if lastCmd != 0 {
			cmd = lastCmd // the command repeats
			if cmd == 'M' {
				cmd = 'L'
			} else if cmd == 'm' {
				cmd = 'l'
			}
		} else {
			break
		}
		rel := cmd >= 'a'
		ox, oy := 0.0, 0.0
		if rel {
			ox, oy = x, y
		}
		ok := true
		switch cmd | 0x20 {
		case 'm':
			v, k := nextNums(2)
			if !k {
				ok = false
				break
			}
			flush()
			x, y = ox+v[0], oy+v[1]
			sx, sy = x, y
			cur = [][2]float64{{x, y}}
		case 'l':
			v, k := nextNums(2)
			if !k {
				ok = false
				break
			}
			lineTo(ox+v[0], oy+v[1])
		case 'h':
			v, k := nextNums(1)
			if !k {
				ok = false
				break
			}
			lineTo(ox+v[0], y)
		case 'v':
			v, k := nextNums(1)
			if !k {
				ok = false
				break
			}
			if rel {
				lineTo(x, y+v[0])
			} else {
				lineTo(x, v[0])
			}
		case 'c':
			v, k := nextNums(6)
			if !k {
				ok = false
				break
			}
			cubic(ox+v[0], oy+v[1], ox+v[2], oy+v[3], ox+v[4], oy+v[5])
		case 's':
			v, k := nextNums(4)
			if !k {
				ok = false
				break
			}
			x1, y1 := x, y
			if lc := lastCmd | 0x20; lc == 'c' || lc == 's' {
				x1, y1 = 2*x-lcx, 2*y-lcy
			}
			cubic(x1, y1, ox+v[0], oy+v[1], ox+v[2], oy+v[3])
		case 'q':
			v, k := nextNums(4)
			if !k {
				ok = false
				break
			}
			quad(ox+v[0], oy+v[1], ox+v[2], oy+v[3])
		case 't':
			v, k := nextNums(2)
			if !k {
				ok = false
				break
			}
			x1, y1 := x, y
			if lc := lastCmd | 0x20; lc == 'q' || lc == 't' {
				x1, y1 = 2*x-lcx, 2*y-lcy
			}
			quad(x1, y1, ox+v[0], oy+v[1])
		case 'a':
			v, k := nextNums(3)
			if !k {
				ok = false
				break
			}
			large, k1 := nextFlag()
			sweep, k2 := nextFlag()
			end, k3 := nextNums(2)
			if !k1 || !k2 || !k3 {
				ok = false
				break
			}
			arc(x, y, v[0], v[1], v[2], large != 0, sweep != 0, ox+end[0], oy+end[1], lineTo)
		case 'z':
			if cur != nil {
				cur = append(cur, [2]float64{sx, sy})
			}
			x, y = sx, sy
			flush()
			cur = nil
		default:
			ok = false
		}
		if !ok {
			break
		}
		lastCmd = cmd
		if cmd|0x20 == 'z' {
			lastCmd = 0
		}
	}
	flush()
	return polys
}

func curveSteps(x0, y0, x1, y1, x2, y2, x3, y3 float64) int {
	l := math.Hypot(x1-x0, y1-y0) + math.Hypot(x2-x1, y2-y1) + math.Hypot(x3-x2, y3-y2)
	return max(4, min(64, int(l/2)))
}

// arc draws an elliptical arc (SVG's endpoint form) as short lines.
func arc(x1, y1, rx, ry, phi float64, large, sweep bool, x2, y2 float64, lineTo func(float64, float64)) {
	if rx == 0 || ry == 0 {
		lineTo(x2, y2)
		return
	}
	rx, ry = math.Abs(rx), math.Abs(ry)
	p := phi * math.Pi / 180
	cp, sp := math.Cos(p), math.Sin(p)
	dx, dy := (x1-x2)/2, (y1-y2)/2
	x1p := cp*dx + sp*dy
	y1p := -sp*dx + cp*dy
	lam := x1p*x1p/(rx*rx) + y1p*y1p/(ry*ry)
	if lam > 1 {
		s := math.Sqrt(lam)
		rx, ry = rx*s, ry*s
	}
	num := rx*rx*ry*ry - rx*rx*y1p*y1p - ry*ry*x1p*x1p
	den := rx*rx*y1p*y1p + ry*ry*x1p*x1p
	co := 0.0
	if den != 0 {
		co = math.Sqrt(math.Max(0, num/den))
	}
	if large == sweep {
		co = -co
	}
	cxp := co * rx * y1p / ry
	cyp := -co * ry * x1p / rx
	cx := cp*cxp - sp*cyp + (x1+x2)/2
	cy := sp*cxp + cp*cyp + (y1+y2)/2
	angle := func(ux, uy, vx, vy float64) float64 {
		a := math.Atan2(ux*vy-uy*vx, ux*vx+uy*vy)
		return a
	}
	t1 := angle(1, 0, (x1p-cxp)/rx, (y1p-cyp)/ry)
	dt := angle((x1p-cxp)/rx, (y1p-cyp)/ry, (-x1p-cxp)/rx, (-y1p-cyp)/ry)
	if !sweep && dt > 0 {
		dt -= 2 * math.Pi
	} else if sweep && dt < 0 {
		dt += 2 * math.Pi
	}
	steps := max(4, min(64, int(math.Abs(dt)*math.Max(rx, ry)/2)))
	for k := 1; k <= steps; k++ {
		t := t1 + dt*float64(k)/float64(steps)
		ex, ey := rx*math.Cos(t), ry*math.Sin(t)
		lineTo(cp*ex-sp*ey+cx, sp*ex+cp*ey+cy)
	}
}
