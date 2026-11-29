package main

// Computed styles: an element's declarations (css.go) turned into the values layout uses, with
// inheritance, custom properties and var(), and units (px, em, rem, %, vw, vh, calc(), min(),
// max(), clamp()) resolved as far as they can be before layout.

import (
	"math"
	"strconv"
	"strings"
)

// length is px + pct% of what it's a percentage of, kept within [lo, hi].
type length struct {
	px, pct float64
	lo, hi  float64
	auto    bool
	set     bool
}

var autoLen = length{auto: true, lo: math.Inf(-1), hi: math.Inf(1)}

func pxLen(v float64) length { return length{px: v, set: true, lo: math.Inf(-1), hi: math.Inf(1)} }

// of resolves the length against base (what 100% is).
func (l length) of(base float64) float64 {
	v := l.px + l.pct*base/100
	return math.Max(l.lo, math.Min(l.hi, v))
}

func (l length) hasPct() bool { return l.pct != 0 }

type cstyle struct {
	display   string
	position  string
	float     string
	color     uint32
	colorA    uint8
	bg        uint32
	bgA       uint8
	bgImage   string // url
	bgGrad    string // a linear-gradient(...)
	bgSize    string
	bgPos     string
	bgRepeat  bool
	fontSize  float64
	weight    int
	italic    bool
	mono      bool
	lineH     float64 // a multiple of the font size if lineHMul, else px; 0: normal
	lineHMul  bool
	textAlign string
	underline bool
	strike    bool
	white     string // normal, pre, nowrap, pre-wrap, pre-line
	transform string
	hidden    bool // visibility: hidden (or opacity: 0)
	margin    [4]length // top, right, bottom, left
	padding   [4]length
	borderW   [4]float64
	borderC   [4]uint32
	borderA   [4]uint8
	borderS   [4]bool // the side has a style that draws
	radius    length
	width     length
	height    length
	minW      length
	maxW      length
	minH      length
	maxH      length
	borderBox bool
	flexDir   string
	flexWrap  bool
	justify   string
	alignIt   string
	alignSelf string
	rowGap    length
	colGap    length
	grow      float64
	shrink    float64
	basis     length
	order     int
	gridCols  string
	gridCol   string
	gridRow   string
	gridArea  string     // the named area it goes in
	areas     [][]string // grid-template-areas: names, row by row
	listStyle string
	listImage bool
	vAlign    string
	objectFit string
	ratio     float64 // aspect-ratio, width / height; 0: none
	top, left length
	srOnly    bool // clipped to nothing (the "visually hidden" pattern)
	vars      map[string]string
	fontSet   bool
	overflowX bool // overflow hidden/auto: scrolls or clips, so its content can't widen it
	iconFont  bool // its font draws icons for words ("arrow_drop_down"): the words aren't shown
	offscreen bool // moved out of sight with transform
	lineClamp int  // -webkit-line-clamp: only this many lines are shown
}

func (s *cstyle) isBold() bool { return s.weight >= 600 }

func (s *cstyle) lineHeight() float64 {
	switch {
	case s.lineH == 0:
		return math.Round(s.fontSize * 1.3)
	case s.lineHMul:
		return math.Round(s.lineH * s.fontSize)
	}
	return math.Round(s.lineH)
}

func rootStyle(vw int) *cstyle {
	s := &cstyle{display: "block", color: textColor, colorA: 255, fontSize: 16, weight: 400, textAlign: "start",
		white: "normal", listStyle: "disc", shrink: 1, basis: autoLen, vars: map[string]string{}}
	s.resetBox()
	return s
}

func (s *cstyle) resetBox() {
	for i := range s.margin {
		s.margin[i] = pxLen(0)
		s.padding[i] = pxLen(0)
		s.borderW[i] = 3
		s.borderS[i] = false
		s.borderC[i] = s.color
		s.borderA[i] = s.colorA
	}
	s.width, s.height, s.minW, s.minH = autoLen, autoLen, autoLen, autoLen
	s.maxW, s.maxH = autoLen, autoLen
	s.radius = pxLen(0)
	s.basis = autoLen
	s.rowGap, s.colGap = pxLen(0), pxLen(0)
	s.top, s.left = autoLen, autoLen
}

// inherit makes a child's style: the inherited properties from s, the others as they start.
func (s *cstyle) inherit() *cstyle {
	c := &cstyle{
		display: "inline", color: s.color, colorA: s.colorA, fontSize: s.fontSize, weight: s.weight,
		italic: s.italic, mono: s.mono, iconFont: s.iconFont, lineH: s.lineH, lineHMul: s.lineHMul, textAlign: s.textAlign,
		white: s.white, transform: s.transform, hidden: s.hidden, listStyle: s.listStyle, listImage: s.listImage,
		shrink: 1, vars: s.vars, flexDir: "row", justify: "normal", alignIt: "normal", alignSelf: "auto",
	}
	c.resetBox()
	return c
}

// ---- values ----

type cssEnv struct {
	vw, vh float64
	root   float64 // the root element's font size (rem)
}

// substitute replaces var(--name, fallback) with the custom properties' values.
func substitute(v string, vars map[string]string, depth int) string {
	if !strings.Contains(v, "var(") || depth > 8 {
		return v
	}
	var b strings.Builder
	for {
		i := strings.Index(v, "var(")
		if i < 0 {
			b.WriteString(v)
			break
		}
		b.WriteString(v[:i])
		d, j := 0, i+3
		for ; j < len(v); j++ {
			if v[j] == '(' {
				d++
			} else if v[j] == ')' {
				d--
				if d == 0 {
					break
				}
			}
		}
		if j >= len(v) {
			break
		}
		inner := v[i+4 : j]
		name, fallback := inner, ""
		if k := strings.IndexByte(inner, ','); k >= 0 {
			name, fallback = inner[:k], strings.TrimSpace(inner[k+1:])
		}
		val, ok := vars[strings.TrimSpace(name)]
		if !ok || strings.TrimSpace(val) == "" {
			val = fallback
		}
		b.WriteString(substitute(val, vars, depth+1))
		v = v[j+1:]
	}
	return b.String()
}

// fields splits a value at top-level spaces (not inside parentheses).
func fields(v string) []string {
	var out []string
	depth, start := 0, -1
	for i := 0; i < len(v); i++ {
		c := v[i]
		if c == '(' {
			depth++
		} else if c == ')' {
			depth--
		}
		space := depth == 0 && (c == ' ' || c == '\t' || c == '\n' || c == '\r')
		if space {
			if start >= 0 {
				out = append(out, v[start:i])
				start = -1
			}
		} else if start < 0 {
			start = i
		}
	}
	if start >= 0 {
		out = append(out, v[start:])
	}
	return out
}

// parseLength reads a length (or a percentage); ok is false when v isn't one.
func parseLength(v string, fontSize float64, env cssEnv) (length, bool) {
	v = strings.TrimSpace(strings.ToLower(v))
	switch v {
	case "auto", "none", "fit-content", "max-content", "min-content", "initial", "unset", "revert", "normal":
		return autoLen, v != ""
	case "0":
		return pxLen(0), true
	}
	if strings.HasPrefix(v, "calc(") || strings.HasPrefix(v, "-webkit-calc(") {
		inner := v[strings.IndexByte(v, '(')+1:]
		inner = strings.TrimSuffix(inner, ")")
		p := calcParser{s: inner, font: fontSize, env: env}
		a, ok := p.sum()
		if !ok {
			return autoLen, false
		}
		l := pxLen(a.px)
		l.pct = a.pct
		return l, true
	}
	for _, fn := range []string{"min(", "max(", "clamp("} {
		if strings.HasPrefix(v, fn) {
			args := splitTop(strings.TrimSuffix(v[len(fn):], ")"), ',')
			var ls []length
			for _, a := range args {
				l, ok := parseLength(a, fontSize, env)
				if !ok || l.auto {
					return autoLen, false
				}
				ls = append(ls, l)
			}
			switch {
			case fn == "clamp(" && len(ls) == 3:
				l := ls[1]
				if !ls[0].hasPct() {
					l.lo = ls[0].px
				}
				if !ls[2].hasPct() {
					l.hi = ls[2].px
				}
				return l, true
			case len(ls) >= 1:
				// One that has a percentage stays; the plain ones cap it.
				var pctL *length
				best := math.NaN()
				for i := range ls {
					if ls[i].hasPct() {
						pctL = &ls[i]
						continue
					}
					if math.IsNaN(best) || (fn == "min(" && ls[i].px < best) || (fn == "max(" && ls[i].px > best) {
						best = ls[i].px
					}
				}
				if pctL == nil {
					return pxLen(best), true
				}
				l := *pctL
				if !math.IsNaN(best) {
					if fn == "min(" {
						l.hi = best
					} else {
						l.lo = best
					}
				}
				return l, true
			}
			return autoLen, false
		}
	}
	px, pct, ok := unitValue(v, fontSize, env)
	if !ok {
		return autoLen, false
	}
	l := pxLen(px)
	l.pct = pct
	return l, true
}

// unitValue reads one number with a unit: px for absolute ones, pct for percentages.
func unitValue(v string, fontSize float64, env cssEnv) (px, pct float64, ok bool) {
	end := 0
	for end < len(v) && (v[end] >= '0' && v[end] <= '9' || v[end] == '.' || v[end] == '-' || v[end] == '+' || v[end] == 'e' && end+1 < len(v) && (v[end+1] >= '0' && v[end+1] <= '9' || v[end+1] == '-')) {
		end++
	}
	f, err := strconv.ParseFloat(v[:end], 64)
	if err != nil {
		return 0, 0, false
	}
	switch v[end:] {
	case "px", "":
		if v[end:] == "" && f != 0 {
			return f, 0, true // a unitless number (line-height, flex): taken as px here
		}
		return f, 0, true
	case "%":
		return 0, f, true
	case "em":
		return f * fontSize, 0, true
	case "rem":
		return f * env.root, 0, true
	case "ex", "ch":
		return f * fontSize * 0.5, 0, true
	case "vw":
		return f * env.vw / 100, 0, true
	case "vh", "dvh", "svh", "lvh":
		return f * env.vh / 100, 0, true
	case "vmin":
		return f * math.Min(env.vw, env.vh) / 100, 0, true
	case "vmax":
		return f * math.Max(env.vw, env.vh) / 100, 0, true
	case "pt":
		return f * 4 / 3, 0, true
	case "pc":
		return f * 16, 0, true
	case "in":
		return f * 96, 0, true
	case "cm":
		return f * 96 / 2.54, 0, true
	case "mm":
		return f * 96 / 25.4, 0, true
	case "q":
		return f * 96 / 101.6, 0, true
	case "lh":
		return f * fontSize * 1.3, 0, true
	}
	return 0, 0, false
}

// calc(): sums of terms, products by plain numbers.
type calcVal struct{ px, pct, num float64; plain bool }

type calcParser struct {
	s    string
	i    int
	font float64
	env  cssEnv
}

func (p *calcParser) skip() {
	for p.i < len(p.s) && (p.s[p.i] == ' ' || p.s[p.i] == '\n' || p.s[p.i] == '\t') {
		p.i++
	}
}

func (p *calcParser) sum() (calcVal, bool) {
	a, ok := p.product()
	if !ok {
		return a, false
	}
	for {
		p.skip()
		if p.i >= len(p.s) || (p.s[p.i] != '+' && p.s[p.i] != '-') {
			return a, true
		}
		op := p.s[p.i]
		p.i++
		b, ok := p.product()
		if !ok {
			return a, false
		}
		if op == '-' {
			b.px, b.pct, b.num = -b.px, -b.pct, -b.num
		}
		a = calcVal{px: a.px + b.px, pct: a.pct + b.pct, num: a.num + b.num, plain: a.plain && b.plain}
	}
}

func (p *calcParser) product() (calcVal, bool) {
	a, ok := p.term()
	if !ok {
		return a, false
	}
	for {
		p.skip()
		if p.i >= len(p.s) || (p.s[p.i] != '*' && p.s[p.i] != '/') {
			return a, true
		}
		op := p.s[p.i]
		p.i++
		b, ok := p.term()
		if !ok {
			return a, false
		}
		switch {
		case op == '*' && b.plain:
			a = calcVal{px: a.px * b.num, pct: a.pct * b.num, num: a.num * b.num, plain: a.plain}
		case op == '*' && a.plain:
			a = calcVal{px: b.px * a.num, pct: b.pct * a.num, num: a.num * b.num}
		case op == '/' && b.plain && b.num != 0:
			a = calcVal{px: a.px / b.num, pct: a.pct / b.num, num: a.num / b.num, plain: a.plain}
		default:
			return a, false
		}
	}
}

func (p *calcParser) term() (calcVal, bool) {
	p.skip()
	if p.i >= len(p.s) {
		return calcVal{}, false
	}
	if p.s[p.i] == '(' || strings.HasPrefix(p.s[p.i:], "calc(") {
		if p.s[p.i] != '(' {
			p.i += 4
		}
		p.i++
		v, ok := p.sum()
		p.skip()
		if p.i < len(p.s) && p.s[p.i] == ')' {
			p.i++
		}
		return v, ok
	}
	start := p.i
	if p.s[p.i] == '-' || p.s[p.i] == '+' {
		p.i++
	}
	for p.i < len(p.s) && (p.s[p.i] >= '0' && p.s[p.i] <= '9' || p.s[p.i] == '.' || p.s[p.i] >= 'a' && p.s[p.i] <= 'z' || p.s[p.i] == '%') {
		p.i++
	}
	tok := p.s[start:p.i]
	if f, err := strconv.ParseFloat(tok, 64); err == nil {
		return calcVal{num: f, plain: true}, true
	}
	px, pct, ok := unitValue(tok, p.font, p.env)
	return calcVal{px: px, pct: pct}, ok
}

// ---- colors ----

var namedColors = map[string]uint32{
	"black": 0x000000, "white": 0xffffff, "red": 0xff0000, "green": 0x008000, "blue": 0x0000ff,
	"yellow": 0xffff00, "gray": 0x808080, "grey": 0x808080, "silver": 0xc0c0c0, "maroon": 0x800000,
	"purple": 0x800080, "fuchsia": 0xff00ff, "magenta": 0xff00ff, "lime": 0x00ff00, "olive": 0x808000,
	"navy": 0x000080, "teal": 0x008080, "aqua": 0x00ffff, "cyan": 0x00ffff, "orange": 0xffa500,
	"pink": 0xffc0cb, "brown": 0xa52a2a, "gold": 0xffd700, "indigo": 0x4b0082, "violet": 0xee82ee,
	"darkgray": 0xa9a9a9, "darkgrey": 0xa9a9a9, "lightgray": 0xd3d3d3, "lightgrey": 0xd3d3d3,
	"dimgray": 0x696969, "dimgrey": 0x696969, "gainsboro": 0xdcdcdc, "whitesmoke": 0xf5f5f5,
	"darkblue": 0x00008b, "darkred": 0x8b0000, "darkgreen": 0x006400, "lightblue": 0xadd8e6,
	"lightgreen": 0x90ee90, "skyblue": 0x87ceeb, "steelblue": 0x4682b4, "royalblue": 0x4169e1,
	"dodgerblue": 0x1e90ff, "deepskyblue": 0x00bfff, "cornflowerblue": 0x6495ed, "midnightblue": 0x191970,
	"slategray": 0x708090, "slategrey": 0x708090, "lightslategray": 0x778899, "darkslategray": 0x2f4f4f,
	"crimson": 0xdc143c, "tomato": 0xff6347, "coral": 0xff7f50, "salmon": 0xfa8072, "firebrick": 0xb22222,
	"orangered": 0xff4500, "darkorange": 0xff8c00, "khaki": 0xf0e68c, "beige": 0xf5f5dc, "ivory": 0xfffff0,
	"linen": 0xfaf0e6, "lavender": 0xe6e6fa, "plum": 0xdda0dd, "orchid": 0xda70d6, "tan": 0xd2b48c,
	"chocolate": 0xd2691e, "sienna": 0xa0522d, "peru": 0xcd853f, "wheat": 0xf5deb3, "seagreen": 0x2e8b57,
	"forestgreen": 0x228b22, "limegreen": 0x32cd32, "turquoise": 0x40e0d0, "aquamarine": 0x7fffd4,
	"mintcream": 0xf5fffa, "honeydew": 0xf0fff0, "aliceblue": 0xf0f8ff, "ghostwhite": 0xf8f8ff,
	"snow": 0xfffafa, "seashell": 0xfff5ee, "floralwhite": 0xfffaf0, "oldlace": 0xfdf5e6,
	"antiquewhite": 0xfaebd7, "papayawhip": 0xffefd5, "blanchedalmond": 0xffebcd, "bisque": 0xffe4c4,
	"moccasin": 0xffe4b5, "navajowhite": 0xffdead, "peachpuff": 0xffdab9, "mistyrose": 0xffe4e1,
	"lavenderblush": 0xfff0f5, "cornsilk": 0xfff8dc, "lemonchiffon": 0xfffacd, "lightyellow": 0xffffe0,
	"lightcyan": 0xe0ffff, "azure": 0xf0ffff, "powderblue": 0xb0e0e6, "lightsteelblue": 0xb0c4de,
	"darkcyan": 0x008b8b, "cadetblue": 0x5f9ea0, "darkslateblue": 0x483d8b, "slateblue": 0x6a5acd,
	"mediumslateblue": 0x7b68ee, "mediumpurple": 0x9370db, "blueviolet": 0x8a2be2, "darkviolet": 0x9400d3,
	"darkorchid": 0x9932cc, "darkmagenta": 0x8b008b, "mediumvioletred": 0xc71585, "deeppink": 0xff1493,
	"hotpink": 0xff69b4, "palevioletred": 0xdb7093, "lightpink": 0xffb6c1, "rosybrown": 0xbc8f8f,
	"indianred": 0xcd5c5c, "lightcoral": 0xf08080, "darksalmon": 0xe9967a, "lightsalmon": 0xffa07a,
	"goldenrod": 0xdaa520, "darkgoldenrod": 0xb8860b, "palegoldenrod": 0xeee8aa, "darkkhaki": 0xbdb76b,
	"olivedrab": 0x6b8e23, "yellowgreen": 0x9acd32, "greenyellow": 0xadff2f, "chartreuse": 0x7fff00,
	"lawngreen": 0x7cfc00, "springgreen": 0x00ff7f, "mediumspringgreen": 0x00fa9a, "palegreen": 0x98fb98,
	"darkseagreen": 0x8fbc8f, "mediumseagreen": 0x3cb371, "lightseagreen": 0x20b2aa, "darkturquoise": 0x00ced1,
	"mediumturquoise": 0x48d1cc, "paleturquoise": 0xafeeee, "mediumaquamarine": 0x66cdaa, "darkolivegreen": 0x556b2f,
	"saddlebrown": 0x8b4513, "burlywood": 0xdeb887, "sandybrown": 0xf4a460, "rebeccapurple": 0x663399,
	"thistle": 0xd8bfd8, "mediumorchid": 0xba55d3, "mediumblue": 0x0000cd, "lightskyblue": 0x87cefa,
}

// parseColor reads a CSS color. current is currentColor.
func parseColor(v string, current uint32, currentA uint8) (uint32, uint8, bool) {
	v = strings.ToLower(strings.TrimSpace(v))
	switch v {
	case "transparent":
		return 0, 0, true
	case "currentcolor", "inherit":
		return current, currentA, true
	case "canvas", "field", "buttonface":
		return 0xffffff, 255, true
	case "canvastext", "fieldtext", "buttontext":
		return textColor, 255, true
	case "linktext":
		return linkColor, 255, true
	}
	if c, ok := namedColors[v]; ok {
		return c, 255, true
	}
	// light-dark(light, dark): pages are shown light. color-mix(in srgb, a 30%, b): roughly a.
	if strings.HasPrefix(v, "light-dark(") && strings.HasSuffix(v, ")") {
		args := splitTop(v[len("light-dark("):len(v)-1], ',')
		return parseColor(args[0], current, currentA)
	}
	if strings.HasPrefix(v, "color-mix(") && strings.HasSuffix(v, ")") {
		args := splitTop(v[len("color-mix("):len(v)-1], ',')
		if len(args) >= 3 {
			a := fields(strings.TrimSpace(args[1]))
			b := fields(strings.TrimSpace(args[2]))
			if len(a) > 0 && len(b) > 0 {
				ca, aa, ok1 := parseColor(a[0], current, currentA)
				cb, ab, ok2 := parseColor(b[0], current, currentA)
				if ok1 && ok2 {
					f := 0.5
					if len(a) > 1 {
						if p, err := strconv.ParseFloat(strings.TrimSuffix(a[1], "%"), 64); err == nil {
							f = p / 100
						}
					} else if len(b) > 1 {
						if p, err := strconv.ParseFloat(strings.TrimSuffix(b[1], "%"), 64); err == nil {
							f = 1 - p/100
						}
					}
					mixc := func(sh uint) uint32 {
						x, y := float64(ca>>sh&0xff), float64(cb>>sh&0xff)
						return uint32(math.Round(x*f+y*(1-f))) << sh
					}
					return mixc(16) | mixc(8) | mixc(0), uint8(float64(aa)*f + float64(ab)*(1-f)), true
				}
			}
		}
	}
	if strings.HasPrefix(v, "#") {
		h := v[1:]
		x, err := strconv.ParseUint(h, 16, 64)
		if err != nil {
			return 0, 0, false
		}
		switch len(h) {
		case 3:
			r, g, b := x>>8&0xf, x>>4&0xf, x&0xf
			return uint32(r*0x11<<16 | g*0x11<<8 | b*0x11), 255, true
		case 4:
			r, g, b, a := x>>12&0xf, x>>8&0xf, x>>4&0xf, x&0xf
			return uint32(r*0x11<<16 | g*0x11<<8 | b*0x11), uint8(a * 0x11), true
		case 6:
			return uint32(x), 255, true
		case 8:
			return uint32(x >> 8), uint8(x), true
		}
		return 0, 0, false
	}
	open := strings.IndexByte(v, '(')
	if open < 0 || !strings.HasSuffix(v, ")") {
		return 0, 0, false
	}
	fn := v[:open]
	args := strings.FieldsFunc(v[open+1:len(v)-1], func(r rune) bool { return r == ',' || r == ' ' || r == '/' })
	if len(args) < 3 {
		return 0, 0, false
	}
	num := func(s string, scale float64) float64 {
		if strings.HasSuffix(s, "%") {
			f, _ := strconv.ParseFloat(s[:len(s)-1], 64)
			return f / 100 * scale
		}
		s = strings.TrimSuffix(strings.TrimSuffix(s, "deg"), "none")
		f, _ := strconv.ParseFloat(s, 64)
		return f
	}
	alpha := 255.0
	if len(args) >= 4 {
		a := args[3]
		if strings.HasSuffix(a, "%") {
			alpha = num(a, 255)
		} else {
			alpha = num(a, 1) * 255
		}
	}
	clamp := func(f float64) uint32 { return uint32(math.Max(0, math.Min(255, math.Round(f)))) }
	switch fn {
	case "oklch", "oklab", "lch", "lab":
		l := num(args[0], 1)
		if strings.HasSuffix(args[0], "%") {
			l = num(args[0], 1)
		}
		var a, b float64
		if fn == "oklch" || fn == "lch" {
			c := num(args[1], map[bool]float64{true: 0.4, false: 150}[fn == "oklch"])
			h := num(args[2], 1) * math.Pi / 180
			a, b = c*math.Cos(h), c*math.Sin(h)
		} else {
			a = num(args[1], map[bool]float64{true: 0.4, false: 125}[fn == "oklab"])
			b = num(args[2], map[bool]float64{true: 0.4, false: 125}[fn == "oklab"])
		}
		var r, g, bl float64
		if fn == "oklch" || fn == "oklab" {
			r, g, bl = oklabToSRGB(l, a, b)
		} else {
			if strings.HasSuffix(args[0], "%") {
				l *= 100
			}
			r, g, bl = labToSRGB(l, a, b)
		}
		return clamp(r*255)<<16 | clamp(g*255)<<8 | clamp(bl*255), uint8(clamp(alpha)), true
	case "rgb", "rgba":
		r, g, b := num(args[0], 255), num(args[1], 255), num(args[2], 255)
		return clamp(r)<<16 | clamp(g)<<8 | clamp(b), uint8(clamp(alpha)), true
	case "hsl", "hsla":
		h := math.Mod(num(args[0], 1), 360) / 360
		if h < 0 {
			h++
		}
		s, l := num(strings.TrimSuffix(args[1], "%"), 1)/100, num(strings.TrimSuffix(args[2], "%"), 1)/100
		if !strings.HasSuffix(args[1], "%") {
			s = num(args[1], 1) / 100
		}
		r, g, b := hslToRGB(h, s, l)
		return clamp(r*255)<<16 | clamp(g*255)<<8 | clamp(b*255), uint8(clamp(alpha)), true
	}
	return 0, 0, false
}

func hslToRGB(h, s, l float64) (float64, float64, float64) {
	if s == 0 {
		return l, l, l
	}
	q := l * (1 + s)
	if l >= 0.5 {
		q = l + s - l*s
	}
	p := 2*l - q
	hue := func(t float64) float64 {
		if t < 0 {
			t++
		}
		if t > 1 {
			t--
		}
		switch {
		case t < 1.0/6:
			return p + (q-p)*6*t
		case t < 0.5:
			return q
		case t < 2.0/3:
			return p + (q-p)*(2.0/3-t)*6
		}
		return p
	}
	return hue(h + 1.0/3), hue(h), hue(h - 1.0/3)
}

// ---- computing ----

// compute works out an element's style from its parent's and the declarations that apply.
func compute(parent *cstyle, decls []decl, env cssEnv, isRoot bool) *cstyle {
	s := parent.inherit()
	// Custom properties first (they inherit, so the map is copied when this element sets one).
	copied := false
	for _, d := range decls {
		if strings.HasPrefix(d.prop, "--") {
			if !copied {
				m := make(map[string]string, len(s.vars)+4)
				for k, v := range s.vars {
					m[k] = v
				}
				s.vars = m
				copied = true
			}
			s.vars[d.prop] = d.val
		}
	}
	// Then the font size (em units in everything else depend on it), then the rest.
	for _, d := range decls {
		if d.prop == "font-size" || d.prop == "font" {
			s.apply(parent, d.prop, substitute(d.val, s.vars, 0), env)
		}
	}
	if isRoot {
		env.root = s.fontSize
	}
	for _, d := range decls {
		if strings.HasPrefix(d.prop, "--") || d.prop == "font-size" {
			continue
		}
		if d.prop == "font" {
			continue
		}
		s.apply(parent, d.prop, substitute(d.val, s.vars, 0), env)
	}
	return s
}

func sides(vals []string) [4]string {
	switch len(vals) {
	case 1:
		return [4]string{vals[0], vals[0], vals[0], vals[0]}
	case 2:
		return [4]string{vals[0], vals[1], vals[0], vals[1]}
	case 3:
		return [4]string{vals[0], vals[1], vals[2], vals[1]}
	}
	return [4]string{vals[0], vals[1], vals[2], vals[3]}
}

var sideNames = map[string]int{"top": 0, "right": 1, "bottom": 2, "left": 3,
	"block-start": 0, "inline-end": 1, "block-end": 2, "inline-start": 3}

func (s *cstyle) len(v string, env cssEnv) (length, bool) {
	return parseLength(v, s.fontSize, env)
}

func borderWidth(v string, fs float64, env cssEnv) (float64, bool) {
	switch v {
	case "thin":
		return 1, true
	case "medium":
		return 3, true
	case "thick":
		return 5, true
	}
	l, ok := parseLength(v, fs, env)
	if !ok || l.auto {
		return 0, false
	}
	return l.px, true
}

func borderStyleDraws(v string) (bool, bool) {
	switch v {
	case "none", "hidden":
		return false, true
	case "solid", "dashed", "dotted", "double", "groove", "ridge", "inset", "outset":
		return true, true
	}
	return false, false
}

func (s *cstyle) border(side int, v string, env cssEnv) {
	s.borderS[side] = false
	s.borderW[side] = 3
	s.borderC[side], s.borderA[side] = s.color, s.colorA
	for _, f := range fields(v) {
		f = strings.ToLower(f)
		if draws, ok := borderStyleDraws(f); ok {
			s.borderS[side] = draws
		} else if w, ok := borderWidth(f, s.fontSize, env); ok {
			s.borderW[side] = w
		} else if c, a, ok := parseColor(f, s.color, s.colorA); ok {
			s.borderC[side], s.borderA[side] = c, a
		}
	}
}

func (s *cstyle) apply(parent *cstyle, prop, v string, env cssEnv) {
	lv := strings.ToLower(strings.TrimSpace(v))
	if lv == "inherit" {
		s.inheritOne(parent, prop)
		return
	}
	if lv == "initial" || lv == "unset" || lv == "revert" || lv == "revert-layer" {
		if prop == "display" && lv != "initial" {
			return
		}
		lv = map[string]string{"display": "inline", "color": "inherit", "background-color": "transparent",
			"background": "none", "width": "auto", "height": "auto", "margin": "0", "padding": "0",
			"border": "none", "font-weight": "400", "text-decoration": "none"}[prop]
		if lv == "" || lv == "inherit" {
			s.inheritOne(parent, prop)
			return
		}
		v = lv
	}
	switch prop {
	case "display":
		f := fields(lv)
		if len(f) == 0 {
			return
		}
		d := f[0]
		if len(f) == 2 { // two-value syntax: "block flex", "inline flow-root"
			switch {
			case f[1] == "flex":
				d = map[bool]string{true: "inline-flex", false: "flex"}[f[0] == "inline"]
			case f[1] == "grid":
				d = map[bool]string{true: "inline-grid", false: "grid"}[f[0] == "inline"]
			case f[0] == "inline":
				d = "inline-block"
			default:
				d = "block"
			}
		}
		if d == "flow-root" || d == "-webkit-box" || d == "table-caption" || d == "run-in" {
			d = "block"
		}
		if d == "-webkit-inline-box" {
			d = "inline-block"
		}
		if d == "-webkit-flex" || d == "-ms-flexbox" {
			d = "flex"
		}
		s.display = d
	case "position":
		s.position = lv
	case "float":
		s.float = lv
	case "top", "inset-block-start":
		s.top, _ = s.len(lv, env)
	case "left", "inset-inline-start":
		s.left, _ = s.len(lv, env)
	case "clip":
		if strings.HasPrefix(lv, "rect(") && (strings.Contains(lv, "0 0 0 0") || strings.Contains(lv, "0,0,0,0") ||
			strings.Contains(lv, "1px, 1px, 1px, 1px") || strings.Contains(lv, "1px 1px 1px 1px") || strings.Contains(lv, "0px, 0px, 0px, 0px")) {
			s.srOnly = true
		}
	case "clip-path":
		if strings.Contains(lv, "inset(50%") || strings.Contains(lv, "inset(100%") || lv == "circle(0)" || strings.HasPrefix(lv, "polygon(0 0, 0 0") {
			s.srOnly = true
		}
	case "color":
		if c, a, ok := parseColor(lv, parent.color, parent.colorA); ok {
			s.color, s.colorA = c, a
			for i := range s.borderC {
				if !s.borderS[i] {
					s.borderC[i], s.borderA[i] = c, a
				}
			}
		}
	case "background-color":
		if c, a, ok := parseColor(lv, s.color, s.colorA); ok {
			s.bg, s.bgA = c, a
		}
	case "background", "background-image":
		if prop == "background" {
			s.bg, s.bgA, s.bgImage, s.bgGrad, s.bgSize, s.bgPos = 0, 0, "", "", "", ""
			s.bgRepeat = true
		}
		// Of several layers, the last is the bottom one: its color, and the first picture.
		layers := splitTop(v, ',')
		for li := len(layers) - 1; li >= 0; li-- {
			layer := strings.TrimSpace(layers[li])
			parts := strings.Split(layer, "/")
			for _, f := range fields(layer) {
				fl := strings.ToLower(f)
				switch {
				case strings.HasPrefix(fl, "url("):
					s.bgImage = cssURL(f)
					s.bgGrad = ""
				case strings.Contains(fl, "linear-gradient(") || strings.Contains(fl, "radial-gradient(") || strings.Contains(fl, "conic-gradient("):
					if s.bgImage == "" {
						s.bgGrad = fl
					}
				case fl == "no-repeat":
					s.bgRepeat = false
				case fl == "repeat" || fl == "repeat-x" || fl == "repeat-y":
					s.bgRepeat = true
				case fl == "cover" || fl == "contain":
					s.bgSize = fl
				case fl == "center" || fl == "top" || fl == "bottom" || fl == "left" || fl == "right":
					s.bgPos += fl + " "
				case fl == "none":
					if prop == "background-image" {
						s.bgImage, s.bgGrad = "", ""
					}
				default:
					if prop == "background" {
						if c, a, ok := parseColor(fl, s.color, s.colorA); ok {
							s.bg, s.bgA = c, a
						}
					}
				}
			}
			if len(parts) > 1 && strings.Contains(parts[len(parts)-1], "cover") {
				s.bgSize = "cover"
			} else if len(parts) > 1 && strings.Contains(parts[len(parts)-1], "contain") {
				s.bgSize = "contain"
			}
		}
	case "background-size":
		s.bgSize = lv
	case "background-position":
		s.bgPos = lv
	case "background-repeat":
		s.bgRepeat = !strings.HasPrefix(lv, "no-repeat")
	case "font-size":
		ps := parent.fontSize
		switch lv {
		case "xx-small":
			s.fontSize = 9
		case "x-small":
			s.fontSize = 10
		case "small":
			s.fontSize = 13
		case "medium":
			s.fontSize = 16
		case "large":
			s.fontSize = 18
		case "x-large":
			s.fontSize = 24
		case "xx-large":
			s.fontSize = 32
		case "xxx-large":
			s.fontSize = 48
		case "smaller":
			s.fontSize = ps / 1.2
		case "larger":
			s.fontSize = ps * 1.2
		default:
			if l, ok := parseLength(lv, ps, env); ok && !l.auto {
				s.fontSize = math.Max(1, l.of(ps))
			}
		}
		s.fontSet = true
	case "font-weight":
		switch lv {
		case "bold", "bolder":
			s.weight = 700
		case "normal", "lighter":
			s.weight = 400
		default:
			if w, err := strconv.Atoi(lv); err == nil {
				s.weight = w
			}
		}
	case "font-style":
		s.italic = lv == "italic" || strings.HasPrefix(lv, "oblique")
	case "font-family":
		s.mono = isMonoFamily(lv)
		s.iconFont = isIconFamily(lv)
	case "transform", "translate":
		if (strings.Contains(lv, "translate") && strings.Contains(lv, "100%")) || strings.Contains(lv, "-9999") || strings.Contains(lv, "-1000") {
			s.offscreen = true
		} else if lv == "none" {
			s.offscreen = false
		}
	case "font":
		s.font(parent, lv, env)
	case "line-height":
		switch {
		case lv == "normal":
			s.lineH, s.lineHMul = 0, false
		default:
			if f, err := strconv.ParseFloat(lv, 64); err == nil {
				s.lineH, s.lineHMul = f, true
			} else if l, ok := parseLength(lv, s.fontSize, env); ok && !l.auto {
				if l.pct != 0 {
					s.lineH, s.lineHMul = l.pct/100, true
				} else {
					s.lineH, s.lineHMul = l.px, false
				}
			}
		}
	case "text-align":
		s.textAlign = lv
	case "text-decoration", "text-decoration-line":
		s.underline = strings.Contains(lv, "underline")
		s.strike = strings.Contains(lv, "line-through")
	case "white-space", "white-space-collapse":
		s.white = lv
	case "text-wrap", "text-wrap-mode":
		if lv == "nowrap" {
			s.white = "nowrap"
		}
	case "text-transform":
		s.transform = lv
	case "visibility":
		s.hidden = lv == "hidden" || lv == "collapse"
	case "opacity":
		// opacity: 0 is nearly always faded in by an animation or a script, neither of which
		// run here: what it hides is shown.
	case "margin", "padding", "inset":
		if prop == "inset" {
			return
		}
		vals := sides(fields(lv))
		for i, x := range vals {
			l, ok := s.len(x, env)
			if !ok {
				continue
			}
			if prop == "margin" {
				s.margin[i] = l
			} else if !l.auto {
				s.padding[i] = l
			}
		}
	case "margin-top", "margin-right", "margin-bottom", "margin-left", "padding-top", "padding-right",
		"padding-bottom", "padding-left", "margin-block-start", "margin-block-end", "margin-inline-start",
		"margin-inline-end", "padding-block-start", "padding-block-end", "padding-inline-start", "padding-inline-end":
		k := strings.IndexByte(prop, '-')
		side := sideNames[prop[k+1:]]
		l, ok := s.len(lv, env)
		if !ok {
			return
		}
		if prop[0] == 'm' {
			s.margin[side] = l
		} else if !l.auto {
			s.padding[side] = l
		}
	case "margin-block", "margin-inline", "padding-block", "padding-inline":
		f := fields(lv)
		if len(f) == 0 {
			return
		}
		if len(f) == 1 {
			f = append(f, f[0])
		}
		a, b := 0, 2
		if strings.HasSuffix(prop, "inline") {
			a, b = 3, 1
		}
		la, _ := s.len(f[0], env)
		lb, _ := s.len(f[1], env)
		if strings.HasPrefix(prop, "margin") {
			s.margin[a], s.margin[b] = la, lb
		} else {
			s.padding[a], s.padding[b] = la, lb
		}
	case "border", "border-top", "border-right", "border-bottom", "border-left",
		"border-block-start", "border-block-end", "border-inline-start", "border-inline-end", "border-block", "border-inline":
		switch prop {
		case "border":
			for i := 0; i < 4; i++ {
				s.border(i, lv, env)
			}
		case "border-block":
			s.border(0, lv, env)
			s.border(2, lv, env)
		case "border-inline":
			s.border(1, lv, env)
			s.border(3, lv, env)
		default:
			name := strings.TrimPrefix(prop, "border-")
			s.border(sideNames[name], lv, env)
		}
	case "border-width", "border-style", "border-color":
		vals := sides(fields(lv))
		for i, x := range vals {
			switch prop {
			case "border-width":
				if w, ok := borderWidth(x, s.fontSize, env); ok {
					s.borderW[i] = w
				}
			case "border-style":
				if d, ok := borderStyleDraws(x); ok {
					s.borderS[i] = d
				}
			case "border-color":
				if c, a, ok := parseColor(x, s.color, s.colorA); ok {
					s.borderC[i], s.borderA[i] = c, a
				}
			}
		}
	case "border-top-width", "border-right-width", "border-bottom-width", "border-left-width",
		"border-top-color", "border-right-color", "border-bottom-color", "border-left-color",
		"border-top-style", "border-right-style", "border-bottom-style", "border-left-style",
		"border-block-start-width", "border-block-end-width", "border-inline-start-width", "border-inline-end-width",
		"border-block-start-color", "border-block-end-color", "border-inline-start-color", "border-inline-end-color",
		"border-block-start-style", "border-block-end-style", "border-inline-start-style", "border-inline-end-style":
		rest := strings.TrimPrefix(prop, "border-")
		k := strings.LastIndexByte(rest, '-')
		side, what := sideNames[rest[:k]], rest[k+1:]
		switch what {
		case "width":
			if w, ok := borderWidth(lv, s.fontSize, env); ok {
				s.borderW[side] = w
			}
		case "color":
			if c, a, ok := parseColor(lv, s.color, s.colorA); ok {
				s.borderC[side], s.borderA[side] = c, a
			}
		case "style":
			if d, ok := borderStyleDraws(lv); ok {
				s.borderS[side] = d
			}
		}
	case "border-top-left-radius", "border-top-right-radius", "border-bottom-left-radius", "border-bottom-right-radius",
		"border-start-start-radius", "border-start-end-radius", "border-end-start-radius", "border-end-end-radius":
		if f := fields(lv); len(f) > 0 && s.radius.px == 0 && s.radius.pct == 0 {
			if l, ok := s.len(f[0], env); ok && !l.auto {
				s.radius = l
			}
		}
	case "border-radius":
		f := fields(strings.Split(lv, "/")[0])
		if len(f) > 0 {
			if l, ok := s.len(f[0], env); ok && !l.auto {
				s.radius = l
			}
		}
	case "box-sizing":
		s.borderBox = lv == "border-box"
	case "width", "inline-size":
		s.width, _ = s.len(lv, env)
	case "height", "block-size":
		s.height, _ = s.len(lv, env)
	case "min-width", "min-inline-size":
		s.minW, _ = s.len(lv, env)
	case "max-width", "max-inline-size":
		s.maxW, _ = s.len(lv, env)
	case "min-height", "min-block-size":
		s.minH, _ = s.len(lv, env)
	case "max-height", "max-block-size":
		s.maxH, _ = s.len(lv, env)
	case "flex-direction":
		s.flexDir = lv
	case "flex-wrap":
		s.flexWrap = lv == "wrap" || lv == "wrap-reverse"
	case "flex-flow":
		for _, f := range fields(lv) {
			if strings.HasPrefix(f, "row") || strings.HasPrefix(f, "column") {
				s.flexDir = f
			} else {
				s.flexWrap = f == "wrap" || f == "wrap-reverse"
			}
		}
	case "justify-content":
		s.justify = strings.TrimPrefix(lv, "safe ")
	case "align-items":
		s.alignIt = strings.TrimPrefix(lv, "safe ")
	case "align-self":
		s.alignSelf = lv
	case "place-items":
		s.alignIt = fields(lv)[0]
	case "place-content":
		f := fields(lv)
		s.justify = f[len(f)-1]
	case "gap", "grid-gap":
		f := fields(lv)
		if len(f) == 0 {
			return
		}
		r, _ := s.len(f[0], env)
		c := r
		if len(f) > 1 {
			c, _ = s.len(f[1], env)
		}
		s.rowGap, s.colGap = r, c
	case "row-gap", "grid-row-gap":
		s.rowGap, _ = s.len(lv, env)
	case "column-gap", "grid-column-gap":
		s.colGap, _ = s.len(lv, env)
	case "flex":
		s.flex(lv, env)
	case "flex-grow":
		s.grow, _ = strconv.ParseFloat(lv, 64)
	case "flex-shrink":
		s.shrink, _ = strconv.ParseFloat(lv, 64)
	case "flex-basis":
		if lv == "content" {
			s.basis = autoLen
		} else {
			s.basis, _ = s.len(lv, env)
		}
	case "order":
		s.order, _ = strconv.Atoi(lv)
	case "grid-template-columns":
		s.gridCols = lv
	case "grid-template-areas":
		s.areas = parseAreas(lv)
	case "grid-template", "grid":
		// [ "areas" rows ]* / columns
		if k := strings.LastIndexByte(lv, '/'); k >= 0 {
			s.gridCols = strings.TrimSpace(lv[k+1:])
			if a := parseAreas(lv[:k]); len(a) > 0 {
				s.areas = a
			}
		}
	case "grid-column":
		s.gridCol = lv
	case "grid-row":
		s.gridRow = lv
	case "grid-area":
		if !strings.ContainsAny(lv, "/0123456789") && lv != "auto" {
			s.gridArea = lv
		} else {
			parts := strings.Split(lv, "/")
			s.gridRow = strings.TrimSpace(parts[0])
			if len(parts) >= 2 {
				s.gridCol = strings.TrimSpace(parts[1])
				if len(parts) >= 4 {
					s.gridCol += " / " + strings.TrimSpace(parts[3])
				}
			}
		}
	case "list-style", "list-style-type":
		for _, f := range fields(lv) {
			switch {
			case strings.HasPrefix(f, "url("):
				s.listImage = true
			case f == "inside" || f == "outside":
			default:
				s.listStyle = f
			}
		}
	case "vertical-align":
		s.vAlign = lv
	case "object-fit":
		s.objectFit = lv
	case "aspect-ratio":
		f := strings.FieldsFunc(lv, func(r rune) bool { return r == '/' || r == ' ' })
		var nums []float64
		for _, x := range f {
			if v, err := strconv.ParseFloat(x, 64); err == nil {
				nums = append(nums, v)
			}
		}
		if len(nums) == 1 && nums[0] > 0 {
			s.ratio = nums[0]
		} else if len(nums) >= 2 && nums[1] > 0 {
			s.ratio = nums[0] / nums[1]
		}
	case "-webkit-line-clamp", "line-clamp":
		s.lineClamp, _ = strconv.Atoi(lv)
	case "overflow", "overflow-x":
		s.overflowX = lv != "visible" && lv != ""
	}
}

func (s *cstyle) inheritOne(p *cstyle, prop string) {
	switch prop {
	case "color":
		s.color, s.colorA = p.color, p.colorA
	case "font-size":
		s.fontSize = p.fontSize
	case "font-weight":
		s.weight = p.weight
	case "font-family":
		s.mono = p.mono
	case "line-height":
		s.lineH, s.lineHMul = p.lineH, p.lineHMul
	case "text-align":
		s.textAlign = p.textAlign
	case "background-color", "background":
		s.bg, s.bgA = p.bg, p.bgA
	case "display":
		s.display = p.display
	case "text-decoration":
		s.underline, s.strike = p.underline, p.strike
	case "width":
		s.width = p.width
	case "height":
		s.height = p.height
	}
}

func isIconFamily(v string) bool {
	f := strings.Trim(strings.TrimSpace(strings.Split(v, ",")[0]), `"'`)
	for _, k := range []string{"material icons", "material symbols", "fontawesome", "font awesome", "icomoon", "glyphicons",
		"bootstrap-icons", "remixicon", "feather", "dashicons", "octicons", "ionicons", "icon"} {
		if strings.Contains(f, k) {
			return true
		}
	}
	return false
}

func isMonoFamily(v string) bool {
	for _, f := range strings.Split(v, ",") {
		f = strings.Trim(strings.TrimSpace(f), `"'`)
		switch {
		case f == "monospace" || f == "ui-monospace" || strings.Contains(f, "mono") || strings.Contains(f, "courier") ||
			strings.Contains(f, "consol") || f == "menlo" || f == "monaco" || strings.Contains(f, "code"):
			return true
		case f == "sans-serif" || f == "serif" || f == "system-ui" || f == "-apple-system" || strings.Contains(f, "sans") ||
			strings.Contains(f, "helvetica") || strings.Contains(f, "arial") || strings.Contains(f, "roboto") ||
			strings.Contains(f, "inter") || strings.Contains(f, "georgia") || strings.Contains(f, "times"):
			return false
		}
	}
	return false
}

// font: [style] [weight] size[/line-height] family
func (s *cstyle) font(parent *cstyle, v string, env cssEnv) {
	switch v {
	case "caption", "icon", "menu", "message-box", "small-caption", "status-bar":
		return
	}
	f := fields(v)
	for i, x := range f {
		switch {
		case x == "italic" || x == "oblique":
			s.italic = true
		case x == "bold" || x == "bolder":
			s.weight = 700
		case x == "normal" || x == "small-caps":
		case len(x) == 3 && x[1] == '0' && x[2] == '0':
			s.weight, _ = strconv.Atoi(x)
		default:
			size := x
			lh := ""
			if k := strings.IndexByte(x, '/'); k >= 0 {
				size, lh = x[:k], x[k+1:]
			}
			if l, ok := parseLength(size, parent.fontSize, env); ok && !l.auto {
				s.fontSize = math.Max(1, l.of(parent.fontSize))
				s.fontSet = true
				if lh != "" {
					s.apply(parent, "line-height", lh, env)
				} else {
					s.lineH, s.lineHMul = 0, false
				}
				s.mono = isMonoFamily(strings.Join(f[i+1:], " "))
				return
			}
		}
	}
}

func (s *cstyle) flex(v string, env cssEnv) {
	switch v {
	case "none":
		s.grow, s.shrink, s.basis = 0, 0, autoLen
		return
	case "auto":
		s.grow, s.shrink, s.basis = 1, 1, autoLen
		return
	}
	f := fields(v)
	nums := 0
	s.grow, s.shrink, s.basis = 1, 1, pxLen(0)
	for _, x := range f {
		if n, err := strconv.ParseFloat(x, 64); err == nil {
			if nums == 0 {
				s.grow = n
			} else {
				s.shrink = n
			}
			nums++
		} else if l, ok := s.len(x, env); ok {
			s.basis = l
			if nums == 0 {
				s.grow = 1
			}
		}
	}
}

func cssURL(f string) string {
	k := strings.Index(strings.ToLower(f), "url(")
	if k < 0 {
		return ""
	}
	rest := f[k+4:]
	end := strings.LastIndexByte(rest, ')')
	if end < 0 {
		return ""
	}
	return strings.Trim(strings.TrimSpace(rest[:end]), `"'`)
}

// The user agent's style sheet: how HTML looks before a page says otherwise.
const uaCSS = `
html, body, address, blockquote, center, dialog, div, figure, figcaption, footer, form, header, hr,
legend, listing, main, p, plaintext, pre, search, xmp, article, aside, h1, h2, h3, h4, h5, h6, hgroup,
nav, section, dl, dt, dd, ol, ul, menu, fieldset, details, summary, optgroup { display: block }
head, script, style, link, meta, title, template, noscript, datalist, param, base, area, map, iframe,
object, embed, canvas, audio, track, source, noembed, noframes, dialog:not([open]), [hidden], input[type=hidden],
option, picture > source { display: none }
li { display: list-item }
table { display: table; border-spacing: 2px }
caption { display: block; text-align: center }
thead, tbody, tfoot { display: table-row-group }
tr { display: table-row }
td, th { display: table-cell; padding: 3px 6px; vertical-align: middle }
th { font-weight: bold; text-align: center }
col, colgroup { display: none }
body { margin: 8px; line-height: 1.45 }
p, dl, figure, blockquote, ul, ol, menu, pre, fieldset { margin: 1em 0 }
figure, blockquote { margin: 1em 40px }
dd { margin-left: 40px }
ul, ol, menu { padding-left: 40px }
ul ul, ul ol, ol ul, ol ol { margin: 0 }
ol { list-style-type: decimal }
ul ul, ol ul { list-style-type: circle }
h1 { font-size: 2em; margin: 0.67em 0; font-weight: bold; line-height: 1.2 }
h2 { font-size: 1.5em; margin: 0.83em 0; font-weight: bold; line-height: 1.25 }
h3 { font-size: 1.17em; margin: 1em 0; font-weight: bold; line-height: 1.3 }
h4 { margin: 1.33em 0; font-weight: bold }
h5 { font-size: 0.83em; margin: 1.67em 0; font-weight: bold }
h6 { font-size: 0.67em; margin: 2.33em 0; font-weight: bold }
b, strong { font-weight: bold }
i, em, cite, var, dfn, address { font-style: italic }
small { font-size: smaller }
sub, sup { font-size: smaller }
big { font-size: larger }
code, kbd, samp, tt, pre, listing, xmp, plaintext { font-family: monospace; font-size: 0.9em }
pre, listing, xmp, plaintext { white-space: pre }
textarea { white-space: pre-wrap }
a:link, a[href] { color: #1a62c9; text-decoration: underline }
u, ins { text-decoration: underline }
s, strike, del { text-decoration: line-through }
mark { background-color: #fff3a0 }
center { text-align: center }
hr { border: 1px inset #d8dce1; border-width: 1px 0 0; margin: 0.5em 0; color: #d8dce1 }
blockquote { color: #4b5563 }
fieldset { border: 1px solid #c9ced6; padding: 0.35em 0.75em 0.6em; margin: 0 2px }
legend { padding: 0 2px }
img, svg, video { display: inline-block }
button, input[type=submit], input[type=button], input[type=reset] {
  display: inline-block; background-color: #eef0f3; border: 1px solid #c9ced6; border-radius: 6px;
  padding: 5px 14px; font-size: 14px; color: #1d2129; text-align: center; line-height: 1.3; text-decoration: none }
input, select, textarea { display: inline-block; font-size: 14px }
summary { font-weight: bold }
`

func gammaSRGB(x float64) float64 {
	if x <= 0.0031308 {
		return 12.92 * x
	}
	return 1.055*math.Pow(x, 1/2.4) - 0.055
}

func oklabToSRGB(l, a, b float64) (float64, float64, float64) {
	l_ := l + 0.3963377774*a + 0.2158037573*b
	m_ := l - 0.1055613458*a - 0.0638541728*b
	s_ := l - 0.0894841775*a - 1.2914855480*b
	L, M, S := l_*l_*l_, m_*m_*m_, s_*s_*s_
	r := 4.0767416621*L - 3.3077115913*M + 0.2309699292*S
	g := -1.2684380046*L + 2.6097574011*M - 0.3413193965*S
	bl := -0.0041960863*L - 0.7034186147*M + 1.7076147010*S
	return gammaSRGB(r), gammaSRGB(g), gammaSRGB(bl)
}

func labToSRGB(l, a, b float64) (float64, float64, float64) {
	fy := (l + 16) / 116
	fx, fz := fy+a/500, fy-b/200
	inv := func(t float64) float64 {
		if t*t*t > 0.008856 {
			return t * t * t
		}
		return (116*t - 16) / 903.3
	}
	x, y, z := 0.96422*inv(fx), inv(fy), 0.82521*inv(fz)
	// D50 to sRGB (Bradford adapted).
	r := 3.1338561*x - 1.6168667*y - 0.4906146*z
	g := -0.9787684*x + 1.9161415*y + 0.0334540*z
	bl := 0.0719453*x - 0.2289914*y + 1.4052427*z
	return gammaSRGB(r), gammaSRGB(g), gammaSRGB(bl)
}

// parseAreas reads grid-template-areas' strings: "head head" "nav main".
func parseAreas(v string) [][]string {
	var rows [][]string
	for {
		i := strings.IndexAny(v, `"'`)
		if i < 0 {
			return rows
		}
		j := strings.IndexByte(v[i+1:], v[i])
		if j < 0 {
			return rows
		}
		if f := strings.Fields(v[i+1 : i+1+j]); len(f) > 0 {
			rows = append(rows, f)
		}
		v = v[i+2+j:]
	}
}
