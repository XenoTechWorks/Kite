package main

// Layout: the page's elements, with their computed styles (style.go), become boxes at positions.
// Block boxes stack; inline content is broken into lines; flex and grid containers place their
// children in rows; tables size their columns from what's in them. What comes out is a list of
// runs (page.go): backgrounds and borders, words, pictures and form controls, in painting order.
//
// It doesn't float or position things: a floated box is placed in the line like an inline-block,
// and positioned ones stay where they'd be without it (unless they're hidden off screen).

import (
	"fmt"
	"image"
	"math"
	"net/url"
	"os"
	"sort"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"

	"golang.org/x/net/html"
)

// A text run's look.
type style struct {
	size      float64
	bold      bool
	mono      bool
	italic    bool
	color     uint32
	alpha     uint8
	href      string
	underline bool
	strike    bool
}

// A box's background and borders.
type boxPaint struct {
	bg     uint32
	bgA    uint8
	grad   string
	pic    image.Image // the background picture, when it's here
	size   string
	pos    string
	repeat bool
	bw     [4]int
	bc     [4]uint32
	ba     [4]uint8
	radius int
}

type ictx struct {
	href string
}

type measureKey struct {
	n   *html.Node
	min bool
}

type pendingMarker struct {
	text string
	st   style
	x    int
}

type engine struct {
	sheets    []*sheet
	env       cssEnv
	vw, vh    int
	base      *url.URL
	styles    map[*html.Node]*cstyle
	images    *imageCache
	want      []string
	wanted    map[string]bool
	forms     []*form
	form      *form
	runs      []run
	measuring int
	right     int // while measuring: the furthest right anything reached
	cache     map[measureKey]int
	marker    *pendingMarker
	lastBase  int // the baseline of the last line laid out
	title     string
}

const maxImages = 60

// POLARIS_WHY=CLASS prints how elements of that class came out (for working out pages).
var why = os.Getenv("POLARIS_WHY")

func (e *engine) wantImage(src string) {
	if !e.wanted[src] && len(e.want) < maxImages {
		e.wanted[src] = true
		e.want = append(e.want, src)
	}
}

// ---- styles for the whole document ----

func hints(n *html.Node) []decl {
	var d []decl
	add := func(p, v string) { d = append(d, decl{prop: p, val: v}) }
	dim := func(v string) string {
		v = strings.TrimSpace(v)
		if strings.HasSuffix(v, "%") {
			return v
		}
		v = strings.TrimSuffix(v, "px")
		if f, err := strconv.ParseFloat(v, 64); err == nil && f >= 0 {
			return strconv.FormatFloat(f, 'f', -1, 64) + "px"
		}
		return ""
	}
	switch n.Data {
	case "img", "table", "td", "th", "video", "canvas", "svg", "embed", "object", "col", "iframe", "hr":
		if v := dim(attr(n, "width")); v != "" {
			add("width", v)
		}
		if v := dim(attr(n, "height")); v != "" && n.Data != "td" && n.Data != "th" && n.Data != "table" {
			add("height", v)
		}
	}
	if a := strings.ToLower(attr(n, "align")); a != "" {
		switch n.Data {
		case "table":
			if a == "center" {
				add("margin-left", "auto")
				add("margin-right", "auto")
			}
		case "img":
			if a == "left" || a == "right" {
				add("float", a)
			}
		default:
			add("text-align", a)
		}
	}
	if v := attr(n, "bgcolor"); v != "" {
		add("background-color", v)
	}
	if n.Data == "font" {
		if v := attr(n, "color"); v != "" {
			add("color", v)
		}
		if v := attr(n, "size"); v != "" {
			sizes := map[string]string{"1": "10px", "2": "13px", "3": "16px", "4": "18px", "5": "24px", "6": "32px", "7": "48px",
				"+1": "18px", "+2": "24px", "+3": "32px", "-1": "13px", "-2": "10px"}
			if s, ok := sizes[v]; ok {
				add("font-size", s)
			}
		}
		if v := attr(n, "face"); v != "" {
			add("font-family", v)
		}
	}
	if n.Data == "body" {
		if v := attr(n, "text"); v != "" {
			add("color", v)
		}
	}
	if n.Data == "table" {
		if b := attr(n, "border"); b != "" && b != "0" {
			add("border", "1px solid #c9ced6")
		}
	}
	if v := attr(n, "valign"); v != "" {
		add("vertical-align", v)
	}
	if _, ok := attrOf(n, "nowrap"); ok {
		add("white-space", "nowrap")
	}
	return d
}

func attrOf(n *html.Node, key string) (string, bool) {
	for _, a := range n.Attr {
		if a.Key == key {
			return a.Val, true
		}
	}
	return "", false
}

func (e *engine) computeAll(n *html.Node, parent *cstyle) {
	for c := n.FirstChild; c != nil; c = c.NextSibling {
		if c.Type != html.ElementNode {
			continue
		}
		root := elemParent(c) == nil
		st := compute(parent, declsFor(e.sheets, c, e.vw, e.vh, hints(c)), e.env, root)
		if root {
			e.env.root = st.fontSize
			if st.display == "inline" {
				st.display = "block"
			}
		}
		if c.Data == "title" && e.title == "" && c.FirstChild != nil {
			e.title = c.FirstChild.Data
		}
		e.styles[c] = st
		if why != "" && hasClass(c, why) {
			fmt.Printf("<%s class=%q> display=%s hidden=%v sr=%v color=%06x/%d size=%.1f\n", c.Data, attr(c, "class"), st.display, st.hidden, st.srOnly, st.color, st.colorA, st.fontSize)
			for _, d := range declsFor(e.sheets, c, e.vw, e.vh, hints(c)) {
				fmt.Printf("    %s: %s\n", d.prop, d.val)
			}
			for p := elemParent(c); p != nil; p = elemParent(p) {
				if ps := e.styles[p]; ps != nil {
					fmt.Printf("  in <%s class=%q> display=%s hidden=%v sr=%v\n", p.Data, attr(p, "class"), ps.display, ps.hidden, ps.srOnly)
				}
			}
		}
		e.computeAll(c, st)
	}
}

// ---- helpers ----

func (e *engine) px(l length, base int) int {
	if l.auto {
		return 0
	}
	if l.hasPct() && e.measuring > 0 && base > 1<<18 {
		return int(math.Round(l.px))
	}
	return int(math.Round(l.of(float64(base))))
}

func (e *engine) pads(st *cstyle, cbw int) [4]int {
	var p [4]int
	for i := range p {
		p[i] = max(0, e.px(st.padding[i], cbw))
	}
	return p
}

func borders(st *cstyle) [4]int {
	var b [4]int
	for i := range b {
		if st.borderS[i] && st.borderA[i] > 0 {
			b[i] = int(math.Round(st.borderW[i]))
		}
	}
	return b
}

func (e *engine) margins(st *cstyle, cbw int) [4]int {
	var m [4]int
	for i := range m {
		m[i] = e.px(st.margin[i], cbw)
	}
	return m
}

// definite says whether a width can be worked out (not auto, and not a percentage of something
// being measured).
func (e *engine) definite(l length) bool {
	return !l.auto && !(l.hasPct() && e.measuring > 0)
}

// borderBoxW turns a width property's value into a border-box width.
func (e *engine) borderBoxW(st *cstyle, v int, cbw int) int {
	if st.borderBox {
		return v
	}
	p, b := e.pads(st, cbw), borders(st)
	return v + p[1] + p[3] + b[1] + b[3]
}

func (e *engine) clampW(st *cstyle, w, cbw int) int {
	if e.definite(st.maxW) {
		w = min(w, e.borderBoxW(st, e.px(st.maxW, cbw), cbw))
	}
	if e.definite(st.minW) {
		w = max(w, e.borderBoxW(st, e.px(st.minW, cbw), cbw))
	}
	return max(0, w)
}

// blockBox: a block's border-box width in a containing block cbw wide, and its left margin.
func (e *engine) blockBox(st *cstyle, cbw int) (w, ml int) {
	m := e.margins(st, cbw)
	if e.definite(st.width) {
		w = e.clampW(st, e.borderBoxW(st, e.px(st.width, cbw), cbw), cbw)
	} else {
		w = e.clampW(st, cbw-m[1]-m[3], cbw)
	}
	free := cbw - w
	switch {
	case st.margin[3].auto && st.margin[1].auto:
		ml = max(0, free/2)
	case st.margin[3].auto:
		ml = max(0, free-m[1])
	default:
		ml = m[3]
	}
	return w, ml
}

func paints(st *cstyle) bool {
	if st.bgA > 0 || st.bgImage != "" || st.bgGrad != "" {
		return true
	}
	for i := range st.borderS {
		if st.borderS[i] && st.borderW[i] > 0 && st.borderA[i] > 0 {
			return true
		}
	}
	return false
}

func (e *engine) paint(st *cstyle, w int) *boxPaint {
	p := &boxPaint{bg: st.bg, bgA: st.bgA, grad: st.bgGrad, size: st.bgSize, pos: st.bgPos, repeat: st.bgRepeat,
		radius: e.px(st.radius, w)}
	b := borders(st)
	for i := range b {
		p.bw[i], p.bc[i], p.ba[i] = b[i], st.borderC[i], st.borderA[i]
	}
	if st.bgImage != "" && e.measuring == 0 {
		if u, err := e.base.Parse(st.bgImage); err == nil {
			src := u.String()
			if strings.HasPrefix(src, "data:") {
				p.pic = e.images.data(src)
			} else if img, have := e.images.got[src]; have {
				p.pic = img
			} else {
				e.wantImage(src)
			}
		}
	}
	return p
}

func textStyle(st *cstyle, ctx ictx) style {
	return style{size: st.fontSize, bold: st.isBold(), mono: st.mono, italic: st.italic, color: st.color, alpha: st.colorA,
		href: ctx.href, underline: st.underline, strike: st.strike}
}

func blockLevel(st *cstyle) bool {
	if st.float == "left" || st.float == "right" || st.float == "inline-start" || st.float == "inline-end" {
		return false
	}
	switch st.display {
	case "block", "list-item", "flex", "grid", "table", "table-row-group", "table-header-group",
		"table-footer-group", "table-row", "table-cell", "table-column-group":
		return true
	}
	return false
}

func atomicInline(st *cstyle) bool {
	switch st.display {
	case "inline-block", "inline-flex", "inline-grid", "inline-table":
		return true
	}
	return st.float == "left" || st.float == "right" || st.float == "inline-start" || st.float == "inline-end"
}

// skipped: not shown at all (display: none, or hidden off screen for screen readers).
func (e *engine) skipped(n *html.Node, st *cstyle) bool {
	if st == nil || st.display == "none" || st.srOnly {
		return true
	}
	if st.position == "absolute" || st.position == "fixed" {
		if st.hidden {
			return true // a menu or popup that isn't open
		}
		if (st.left.set && (st.left.px < -400 || st.left.pct <= -50)) || (st.top.set && (st.top.px < -400 || st.top.pct <= -50)) || st.offscreen {
			return true
		}
		if !st.width.auto && !st.width.hasPct() && st.width.px <= 1 && !st.height.auto && st.height.px <= 1 {
			return true
		}
	}
	if !st.width.auto && !st.width.hasPct() && st.width.px <= 1 && !st.height.auto && !st.height.hasPct() && st.height.px <= 1 && st.overflowX {
		return true
	}
	return false
}

func isButton(n *html.Node) bool {
	if n.Data == "button" {
		return true
	}
	if n.Data == "input" {
		switch strings.ToLower(attr(n, "type")) {
		case "submit", "button", "reset", "image":
			return true
		}
	}
	return false
}

func replaced(n *html.Node) bool {
	switch n.Data {
	case "img", "svg", "select", "textarea", "video":
		return true
	case "input":
		return !isButton(n)
	}
	return false
}

func (e *engine) shiftRuns(from, to, dx, dy int) {
	for i := from; i < to; i++ {
		e.runs[i].x += dx
		e.runs[i].y += dy
		e.runs[i].base += dy
	}
}

func (e *engine) noteRight(x int) {
	if e.measuring > 0 && x > e.right {
		e.right = x
	}
}

// ---- forms ----

func (e *engine) enterForm(n *html.Node) func() {
	action := e.base
	if s := attr(n, "action"); s != "" {
		if u, err := e.base.Parse(s); err == nil {
			action = u
		}
	}
	method := strings.ToUpper(attr(n, "method"))
	if method != "POST" {
		method = "GET"
	}
	f := &form{action: action, method: method}
	if e.measuring == 0 {
		e.forms = append(e.forms, f)
	}
	outer := e.form
	e.form = f
	return func() { e.form = outer }
}

func (e *engine) addField(fl *field) {
	if e.measuring > 0 {
		return
	}
	if e.form == nil {
		// A field outside any form gets a form of its own, sent to this page.
		f := &form{action: e.base, method: "GET"}
		e.forms = append(e.forms, f)
		fl.form = f
		f.fields = append(f.fields, fl)
		return
	}
	fl.form = e.form
	e.form.fields = append(e.form.fields, fl)
}

// ---- blocks ----

// layoutBlock lays out a block box (or the inside of an inline-block) with its border box's
// top left at (x, y) and w wide. It returns the box's height (at least forcedH).
func (e *engine) layoutBlock(n *html.Node, st *cstyle, x, y, w int, ctx ictx, forcedH int) int {
	pad, bor := e.pads(st, w), borders(st)
	if e.measuring > 0 && e.definite(st.width) {
		e.noteRight(x + w)
	}
	if n.Data == "a" {
		if href := attr(n, "href"); href != "" && !strings.HasPrefix(href, "javascript:") {
			if u, err := e.base.Parse(href); err == nil {
				ctx.href = u.String()
			}
		}
	}
	if n.Data == "form" {
		defer e.enterForm(n)()
	}
	boxIdx := -1
	if paints(st) && !st.hidden {
		boxIdx = len(e.runs)
		e.runs = append(e.runs, run{kind: runBox, x: x, y: y, w: w, box: e.paint(st, w), st: style{href: ctx.href}})
	}
	cx, cy := x+bor[3]+pad[3], y+bor[0]+pad[0]
	cw := max(0, w-bor[1]-bor[3]-pad[1]-pad[3])
	var mine *pendingMarker
	if st.display == "list-item" && st.listStyle != "none" {
		if text := listMarker(n, st); text != "" {
			mine = &pendingMarker{text: text, st: textStyle(st, ictx{}), x: cx}
			mine.st.underline, mine.st.strike = false, false
			e.marker = mine
		}
	}
	var ch int
	switch st.display {
	case "flex", "inline-flex":
		if strings.HasPrefix(st.flexDir, "column") {
			ch = e.flexColumn(n, st, cx, cy, cw, ctx)
		} else {
			ch = e.flexRow(n, st, cx, cy, cw, ctx)
		}
	case "grid", "inline-grid":
		ch = e.grid(n, st, cx, cy, cw, ctx)
	case "table", "inline-table":
		ch = e.table(n, st, cx, cy, cw, ctx)
	default:
		ch = e.flow(n, st, cx, cy, cw, ctx)
	}
	if mine != nil && e.marker == mine {
		// No line took it (an empty item): it goes on a line of its own.
		e.marker = nil
		f := fontFor(mine.st)
		if f != nil {
			mw := f.Width(mine.text)
			e.runs = append(e.runs, run{kind: runText, x: max(0, cx-mw-6), y: cy, w: mw, h: int(st.lineHeight()),
				base: cy + f.Ascent(), text: mine.text, st: mine.st})
			ch = max(ch, int(st.lineHeight()))
		}
	}
	// A height it's given.
	vert := pad[0] + pad[2] + bor[0] + bor[2]
	if !st.height.auto && !st.height.hasPct() {
		hh := int(math.Round(st.height.px))
		if st.borderBox {
			hh -= vert
		}
		ch = max(0, hh)
	} else if st.ratio > 0 && st.height.auto && e.measuring == 0 {
		ch = max(ch, int(float64(w)/st.ratio)-vert)
	}
	if !st.minH.auto && !st.minH.hasPct() {
		mh := int(st.minH.px)
		if st.borderBox {
			mh -= vert
		}
		ch = max(ch, mh)
	}
	if !st.maxH.auto && !st.maxH.hasPct() && st.overflowX {
		mh := int(st.maxH.px)
		if st.borderBox {
			mh -= vert
		}
		ch = min(ch, max(0, mh))
	}
	total := max(ch+vert, forcedH)
	if boxIdx >= 0 {
		e.runs[boxIdx].h = total
	}
	if isButton(n) && e.measuring == 0 {
		fl := &field{kind: fieldSubmit, name: attr(n, "name"), value: attr(n, "value")}
		t := strings.ToLower(attr(n, "type"))
		if t == "button" || t == "reset" {
			fl.name = ""
		}
		e.addField(fl)
		e.runs = append(e.runs, run{kind: runHit, x: x, y: y, w: w, h: total, fld: fl})
	}
	return total
}

func listMarker(n *html.Node, st *cstyle) string {
	switch st.listStyle {
	case "disc":
		return "•"
	case "circle":
		return "◦"
	case "square":
		return "▪"
	case "decimal", "decimal-leading-zero", "lower-alpha", "lower-latin", "upper-alpha", "upper-latin", "lower-roman", "upper-roman":
		num := 1
		if p := elemParent(n); p != nil {
			if s, err := strconv.Atoi(attr(p, "start")); err == nil {
				num = s
			}
		}
		if v, err := strconv.Atoi(attr(n, "value")); err == nil {
			num = v
		} else {
			for s := prevElem(n); s != nil; s = prevElem(s) {
				if s.Data == "li" {
					num++
				}
			}
		}
		switch st.listStyle {
		case "lower-alpha", "lower-latin":
			if num >= 1 && num <= 26 {
				return string(rune('a'+num-1)) + "."
			}
		case "upper-alpha", "upper-latin":
			if num >= 1 && num <= 26 {
				return string(rune('A'+num-1)) + "."
			}
		case "lower-roman":
			return strings.ToLower(roman(num)) + "."
		case "upper-roman":
			return roman(num) + "."
		case "decimal-leading-zero":
			return fmt.Sprintf("%02d.", num)
		}
		return strconv.Itoa(num) + "."
	case "none":
		return ""
	}
	if strings.HasPrefix(st.listStyle, `"`) {
		return strings.Trim(st.listStyle, `"`)
	}
	return "•"
}

func roman(n int) string {
	if n <= 0 || n > 3999 {
		return strconv.Itoa(n)
	}
	vals := []int{1000, 900, 500, 400, 100, 90, 50, 40, 10, 9, 5, 4, 1}
	syms := []string{"M", "CM", "D", "CD", "C", "XC", "L", "XL", "X", "IX", "V", "IV", "I"}
	var b strings.Builder
	for i, v := range vals {
		for n >= v {
			b.WriteString(syms[i])
			n -= v
		}
	}
	return b.String()
}

func collapse(a, b int) int {
	switch {
	case a >= 0 && b >= 0:
		return max(a, b)
	case a < 0 && b < 0:
		return min(a, b)
	}
	return a + b
}

// flow lays out a block container's children: blocks stacked, inline content in lines.
func (e *engine) flow(n *html.Node, st *cstyle, x, y, w int, ctx ictx) int {
	ic := e.newInline(st, x, y, w)
	ic.maxLines = st.lineClamp
	prevMB := 0
	var place func(c *html.Node, cst *cstyle, cctx ictx)
	place = func(c *html.Node, cst *cstyle, cctx ictx) {
		ic.finishLine()
		if ic.lines > 0 {
			prevMB = 0
			ic.lines = 0
		}
		m := e.margins(cst, w)
		ic.y += collapse(prevMB, m[0])
		var h int
		if replaced(c) {
			h = e.blockReplaced(c, cst, x, ic.y, w, cctx)
		} else {
			bw, ml := e.blockBox(cst, w)
			h = e.layoutBlock(c, cst, x+ml, ic.y, bw, cctx, 0)
		}
		ic.y += h
		prevMB = m[2]
	}
	ic.blockOut = place
	for c := n.FirstChild; c != nil; c = c.NextSibling {
		e.inlineNode(c, st, ic, ctx)
	}
	ic.finishLine()
	if ic.lines == 0 {
		ic.y += max(0, prevMB)
	}
	return ic.y - y
}

// blockReplaced places a picture or form control that's a block of its own.
func (e *engine) blockReplaced(n *html.Node, st *cstyle, x, y, w int, ctx ictx) int {
	it, ok := e.replacedItem(n, st, w, ctx)
	if !ok {
		return 0
	}
	off := it.offX
	if st.margin[3].auto && st.margin[1].auto {
		off = max(0, (w-it.w)/2)
	} else if st.margin[3].auto {
		off = max(0, w-it.w)
	}
	r := it.r
	r.x, r.y = x+off, y+it.offY
	e.noteRight(r.x + r.w)
	if e.measuring == 0 || true {
		e.runs = append(e.runs, r)
	}
	return it.h
}

// ---- inline content ----

type itemKind int

const (
	itemText itemKind = iota
	itemAtomic
)

type item struct {
	kind  itemKind
	r     run   // the text, picture or control (x from the line's start)
	sub   []run // an inline-block's insides, laid out at (0, 0)
	x     int
	w, h  int
	top   int // how far it reaches above the baseline
	bot   int // and below
	offX  int // margins: where the box sits in its item
	offY  int
}

type inlineCtx struct {
	e        *engine
	st       *cstyle // the block's
	x, w     int
	y        int
	line     []item
	curX     int
	space    bool // a space is owed before the next word
	lines    int  // lines finished since the last block
	shown    int  // lines laid out in all
	maxLines int  // line-clamp: no more than this many (0: any number)
	blockOut func(*html.Node, *cstyle, ictx)
}

func (e *engine) newInline(st *cstyle, x, y, w int) *inlineCtx {
	return &inlineCtx{e: e, st: st, x: x, w: w, y: y}
}

func (ic *inlineCtx) finishLine() {
	e := ic.e
	if len(ic.line) == 0 {
		return
	}
	top, bot := 0, 0
	hasText := false
	for _, it := range ic.line {
		top, bot = max(top, it.top), max(bot, it.bot)
		hasText = hasText || it.kind == itemText
	}
	if !hasText {
		// Pictures alone on a line still sit on the block's text baseline.
		if f := fontFor(textStyle(ic.st, ictx{})); f != nil {
			bot = max(bot, min(f.Descent(), 4))
		}
	}
	if ic.maxLines > 0 && ic.shown >= ic.maxLines {
		ic.line = ic.line[:0]
		ic.curX = 0
		ic.space = false
		return
	}
	ic.shown++
	last := ic.line[len(ic.line)-1]
	width := last.x + last.w
	e.noteRight(ic.x + width)
	shift := 0
	if width < ic.w {
		switch ic.st.textAlign {
		case "center", "-webkit-center", "-moz-center":
			shift = (ic.w - width) / 2
		case "right", "end", "-webkit-right":
			shift = ic.w - width
		}
	}
	base := ic.y + top
	for _, it := range ic.line {
		x := ic.x + shift + it.x
		switch it.kind {
		case itemText:
			r := it.r
			r.x = x
			r.base = base
			r.y = base - it.top
			r.h = it.top + it.bot
			e.runs = append(e.runs, r)
		case itemAtomic:
			ay := base - it.top
			if it.sub != nil {
				for _, r := range it.sub {
					r.x += x + it.offX
					r.y += ay + it.offY
					r.base += ay + it.offY
					e.runs = append(e.runs, r)
				}
			} else {
				r := it.r
				r.x, r.y = x+it.offX, ay+it.offY
				e.runs = append(e.runs, r)
			}
		}
	}
	if m := e.marker; m != nil {
		e.marker = nil
		if f := fontFor(m.st); f != nil {
			mw := f.Width(m.text)
			e.runs = append(e.runs, run{kind: runText, x: max(0, m.x-mw-6), y: base - f.Ascent(), w: mw,
				h: f.Ascent() + f.Descent(), base: base, text: m.text, st: m.st})
		}
	}
	e.lastBase = base
	ic.y += top + bot
	ic.line = ic.line[:0]
	ic.curX = 0
	ic.space = false
	ic.lines++
}

func (ic *inlineCtx) place(it item, nowrap bool) {
	if !nowrap && ic.curX+it.w > ic.w && ic.curX > 0 {
		ic.finishLine()
	}
	it.x = ic.curX
	ic.curX += it.w
	ic.line = append(ic.line, it)
}

func textMetrics(st style, lineH int) (top, bot int) {
	f := fontFor(st)
	if f == nil {
		return lineH, 0
	}
	asc, desc := f.Ascent(), f.Descent()
	half := (lineH - asc - desc) / 2
	top = half + asc
	return top, max(0, lineH-top)
}

func transformText(s, how string) string {
	switch how {
	case "uppercase":
		return strings.ToUpper(s)
	case "lowercase":
		return strings.ToLower(s)
	case "capitalize":
		prev := ' '
		return strings.Map(func(r rune) rune {
			out := r
			if unicode.IsSpace(prev) || prev == '(' || prev == '"' {
				out = unicode.ToTitle(r)
			}
			prev = r
			return out
		}, s)
	}
	return s
}

// text lays out a piece of text in st's look.
func (ic *inlineCtx) text(s string, st *cstyle, ctx ictx) {
	if st.hidden || st.iconFont {
		return
	}
	s = transformText(s, st.transform)
	rs := textStyle(st, ctx)
	f := fontFor(rs)
	if f == nil {
		return
	}
	lineH := int(st.lineHeight())
	top, bot := textMetrics(rs, lineH)
	word := func(w string, lead bool, nowrap bool) {
		text := w
		if lead && ic.curX > 0 {
			text = " " + w
		}
		width := f.Width(text)
		if !nowrap && ic.curX+width > ic.w && ic.curX > 0 {
			ic.finishLine()
			text = w
			width = f.Width(text)
		}
		// A word longer than the line is broken where it has to be.
		for !nowrap && ic.e.measuring == 0 && width > ic.w && ic.w > 0 && utf8.RuneCountInString(text) > 1 {
			cut := len(text)
			for cut > 0 && f.Width(text[:cut]) > ic.w-ic.curX {
				_, size := utf8.DecodeLastRuneInString(text[:cut])
				cut -= size
			}
			if cut <= 0 {
				if ic.curX > 0 {
					ic.finishLine()
					continue
				}
				_, cut = utf8.DecodeRuneInString(text)
			}
			part := text[:cut]
			pw := f.Width(part)
			ic.place(item{kind: itemText, r: run{kind: runText, w: pw, text: part, st: rs}, w: pw, top: top, bot: bot}, true)
			ic.finishLine()
			text = strings.TrimLeft(text[cut:], " ")
			width = f.Width(text)
		}
		if text == "" {
			return
		}
		joined := false
		if n := len(ic.line); n > 0 && strings.HasPrefix(text, " ") && rs.href != "" && ic.line[n-1].r.st.href == rs.href {
			joined = true
		}
		ic.place(item{kind: itemText, r: run{kind: runText, w: width, text: text, st: rs, joined: joined}, w: width, top: top, bot: bot}, true)
	}
	switch st.white {
	case "pre", "pre-wrap", "break-spaces", "pre-line", "preserve":
		lines := strings.Split(strings.ReplaceAll(s, "\t", "        "), "\n")
		for i, ln := range lines {
			if i > 0 {
				if len(ic.line) == 0 {
					ic.y += lineH
				} else {
					ic.finishLine()
				}
			}
			if st.white == "pre-line" {
				for j, w := range strings.Fields(ln) {
					word(w, j > 0, false)
				}
				continue
			}
			if ln == "" {
				continue
			}
			if st.white == "pre" {
				w := f.Width(ln)
				ic.place(item{kind: itemText, r: run{kind: runText, w: w, text: ln, st: rs}, w: w, top: top, bot: bot}, true)
				continue
			}
			// pre-wrap: spaces kept, lines broken between words.
			parts := strings.SplitAfter(ln, " ")
			for _, p := range parts {
				if p == "" {
					continue
				}
				w := f.Width(p)
				ic.place(item{kind: itemText, r: run{kind: runText, w: w, text: p, st: rs}, w: w, top: top, bot: bot}, false)
			}
		}
		return
	}
	nowrap := st.white == "nowrap"
	if s != "" && unicode.IsSpace(rune(s[0])) {
		ic.space = true
	}
	words := strings.Fields(s)
	for i, w := range words {
		lead := ic.space || i > 0
		word(w, lead, nowrap && ic.curX > 0)
		ic.space = false
	}
	if s != "" && unicode.IsSpace(rune(s[len(s)-1])) {
		ic.space = true
	}
}

// inlineNode lays out a node that's in a line (or hands a block in it to blockOut).
func (e *engine) inlineNode(n *html.Node, pst *cstyle, ic *inlineCtx, ctx ictx) {
	switch n.Type {
	case html.TextNode:
		ic.text(n.Data, pst, ctx)
		return
	case html.ElementNode:
	default:
		return
	}
	st := e.styles[n]
	if e.skipped(n, st) {
		return
	}
	if st.display == "contents" {
		for c := n.FirstChild; c != nil; c = c.NextSibling {
			e.inlineNode(c, st, ic, ctx)
		}
		return
	}
	if n.Data == "br" {
		if len(ic.line) == 0 {
			ic.y += int(pst.lineHeight())
		} else {
			ic.finishLine()
		}
		return
	}
	if blockLevel(st) {
		ic.blockOut(n, st, ctx)
		return
	}
	if replaced(n) {
		it, ok := e.replacedItem(n, st, ic.w, ctx)
		if ok {
			ic.place(it, false)
			ic.space = true
		} else if alt := strings.TrimSpace(attr(n, "alt")); alt != "" && n.Data == "img" && e.failed(n) {
			dim := *st
			dim.color = dimColor
			ic.text(" ["+alt+"] ", &dim, ctx)
		}
		return
	}
	if n.Data == "a" {
		if href := attr(n, "href"); href != "" && !strings.HasPrefix(href, "javascript:") {
			if u, err := e.base.Parse(href); err == nil {
				ctx.href = u.String()
			}
		}
	}
	if n.Data == "form" {
		defer e.enterForm(n)()
	}
	if atomicInline(st) || isButton(n) || (paints(st) && shortInline(n, e)) {
		e.atomic(n, st, ic, ctx)
		return
	}
	m := e.margins(st, ic.w)
	p, b := e.pads(st, ic.w), borders(st)
	if lead := m[3] + p[3] + b[3]; lead != 0 {
		ic.curX = max(0, ic.curX+lead)
	}
	for c := n.FirstChild; c != nil; c = c.NextSibling {
		e.inlineNode(c, st, ic, ctx)
	}
	if trail := m[1] + p[1] + b[1]; trail != 0 {
		ic.curX = max(0, ic.curX+trail)
	}
}

// shortInline: an inline element with a background that's worth drawing as a box (a label, a tag).
func shortInline(n *html.Node, e *engine) bool {
	count := 0
	var walk func(*html.Node) bool
	walk = func(c *html.Node) bool {
		for k := c.FirstChild; k != nil; k = k.NextSibling {
			if k.Type == html.TextNode {
				count += len(strings.TrimSpace(k.Data))
			} else if k.Type == html.ElementNode {
				if st := e.styles[k]; st != nil && blockLevel(st) {
					return false
				}
				if !walk(k) {
					return false
				}
			}
		}
		return count < 60
	}
	return walk(n)
}

// atomic lays out an inline-block (or floated) box and puts it in the line.
func (e *engine) atomic(n *html.Node, st *cstyle, ic *inlineCtx, ctx ictx) {
	avail := ic.w
	m := e.margins(st, avail)
	var w int
	if e.definite(st.width) {
		w = e.clampW(st, e.borderBoxW(st, e.px(st.width, avail), avail), avail)
	} else {
		w = e.shrinkToFit(n, st, avail-m[1]-m[3], avail)
	}
	s := len(e.runs)
	saveBase := e.lastBase
	e.lastBase = math.MinInt
	saveMarker := e.marker
	e.marker = nil
	h := e.layoutBlock(n, st, 0, 0, w, ctx, 0)
	e.marker = saveMarker
	lineBase := e.lastBase
	e.lastBase = saveBase
	sub := append([]run(nil), e.runs[s:]...)
	e.runs = e.runs[:s]
	it := item{kind: itemAtomic, sub: sub, w: w + m[1] + m[3], h: h + m[0] + m[2], offX: m[3], offY: m[0]}
	if sub == nil {
		it.sub = []run{}
	}
	switch {
	case st.vAlign == "middle":
		f := fontFor(textStyle(ic.st, ictx{}))
		mid := 0
		if f != nil {
			mid = f.Ascent() / 3
		}
		it.top = it.h/2 + mid
		it.bot = it.h - it.top
	case st.vAlign == "top" || st.vAlign == "text-top":
		it.top = 0
		it.bot = it.h
	case lineBase != math.MinInt && !st.overflowX:
		// Its baseline is that of its last line.
		it.top = lineBase + m[0]
		it.bot = max(0, it.h-it.top)
	default:
		it.top = it.h
	}
	if st.float == "right" || st.float == "inline-end" {
		// Floated right: at the end of the line it's on, as far as this goes.
		if ic.curX+it.w <= ic.w {
			ic.place(it, false)
			return
		}
	}
	ic.place(it, false)
	ic.space = false
}

// shrinkToFit is how wide a box that's as wide as its content is, given avail.
func (e *engine) shrinkToFit(n *html.Node, st *cstyle, avail, cbw int) int {
	maxC := e.intrinsic(n, st, false)
	w := maxC
	if maxC > avail {
		w = max(e.intrinsic(n, st, true), avail)
	}
	return e.clampW(st, w, cbw)
}

// intrinsic is n's border-box width at its widest (min false: nothing wrapped) or narrowest.
func (e *engine) intrinsic(n *html.Node, st *cstyle, min_ bool) int {
	key := measureKey{n, min_}
	if v, ok := e.cache[key]; ok {
		return v
	}
	if replaced(n) {
		it, ok := e.replacedItem(n, st, 1<<20, ictx{})
		v := 0
		if ok {
			v = it.w
		}
		e.cache[key] = v
		return v
	}
	if e.definite(st.width) && !st.width.hasPct() {
		v := e.clampW(st, e.borderBoxW(st, e.px(st.width, 0), 0), 0)
		e.cache[key] = v
		return v
	}
	runs, forms, marker, right, base, form := len(e.runs), len(e.forms), e.marker, e.right, e.lastBase, e.form
	e.measuring++
	e.right = 0
	e.marker = nil
	W := 1 << 20
	if min_ {
		W = 1
	}
	p, b := e.pads(st, 0), borders(st)
	e.layoutBlock(n, st, 0, 0, W+p[1]+p[3]+b[1]+b[3], ictx{}, 0)
	v := e.right + p[1] + b[1]
	if min_ {
		v = max(v, p[1]+p[3]+b[1]+b[3])
	}
	e.measuring--
	e.runs, e.forms, e.marker, e.right, e.lastBase, e.form = e.runs[:runs], e.forms[:forms], marker, right, base, form
	e.noteRight(right)
	v = e.clampW(st, v, 0)
	e.cache[key] = v
	return v
}

// ---- pictures and form controls ----

// replacedItem is a picture or form control, sized, for a line (or a block of its own).
func (e *engine) replacedItem(n *html.Node, st *cstyle, avail int, ctx ictx) (it item, ok bool) {
	m := e.margins(st, avail)
	rs := style{href: ctx.href}
	defer func() {
		if st.hidden {
			// visibility: hidden: its place is kept, but it isn't drawn.
			it.r = run{kind: runBox, w: it.r.w, h: it.r.h}
		}
	}()
	switch n.Data {
	case "img", "svg", "video":
		var src string
		var img image.Image
		if n.Data == "svg" {
			src = fmt.Sprintf("svg:%p", n)
			if got, have := e.images.got[src]; have {
				img = got
			} else {
				if sv := svgFromNode(n, st.color); sv != nil {
					img = sv
				}
				e.images.got[src] = img
			}
		} else {
			src = e.imageSource(n)
			if n.Data == "video" {
				src = ""
				if p := attr(n, "poster"); p != "" {
					if u, err := e.base.Parse(p); err == nil {
						src = u.String()
					}
				}
			}
			if src == "" {
				return item{}, false
			}
			if strings.HasPrefix(src, "data:") {
				img = e.images.data(src)
			} else if got, have := e.images.got[src]; have {
				img = got
				if img == nil {
					return item{}, false
				}
			} else {
				e.wantImage(src)
			}
		}
		w, h := e.pictureSize(n, st, img, avail-m[1]-m[3])
		if w <= 0 || h <= 0 {
			return item{}, false
		}
		if img != nil {
			img = e.images.sizedFit(src, img, w, h, st.objectFit)
		}
		r := run{kind: runImage, w: w, h: h, img: img, st: rs}
		return item{kind: itemAtomic, r: r, w: w + m[1] + m[3], h: h + m[0] + m[2], top: h + m[0], bot: m[2], offX: m[3], offY: m[0]}, true
	case "input", "select", "textarea":
		t := strings.ToLower(attr(n, "type"))
		if n.Data == "input" && (t == "checkbox" || t == "radio") {
			_, checked := attrOf(n, "checked")
			r := run{kind: runCheck, w: 14, h: 14, checked: checked, round: t == "radio"}
			return item{kind: itemAtomic, r: r, w: 14 + max(m[1], 4) + max(m[3], 2), h: 14, top: 13, bot: 1, offX: max(m[3], 2)}, true
		}
		if n.Data == "input" && (t == "file" || t == "color" || t == "range" || t == "hidden") {
			return item{}, false
		}
		fl := &field{name: attr(n, "name"), value: attr(n, "value"), placeholder: attr(n, "placeholder")}
		w, h := 220, 30
		if n.Data == "textarea" {
			fl.value = textOf(n)
			w = 420
			if rows, err := strconv.Atoi(attr(n, "rows")); err == nil && rows > 1 {
				h = min(rows, 12)*18 + 12
			}
		}
		if size, err := strconv.Atoi(attr(n, "size")); err == nil && size > 0 {
			w = min(420, max(80, size*9))
		}
		if n.Data == "select" {
			fl.kind = fieldSelect
			w = 180
			var first *html.Node
			var find func(*html.Node)
			find = func(c *html.Node) {
				for o := c.FirstChild; o != nil; o = o.NextSibling {
					if o.Data == "option" && (first == nil || attr(o, "selected") != "") {
						if _, sel := attrOf(o, "selected"); first == nil || sel {
							first = o
						}
					}
					find(o)
				}
			}
			find(n)
			if first != nil {
				fl.value = attr(first, "value")
				if fl.value == "" {
					fl.value = textOf(first)
				}
				fl.placeholder = textOf(first)
				if fw := fontFor(style{size: 14}); fw != nil {
					w = min(320, max(80, fw.Width(fl.placeholder)+40))
				}
			}
		}
		fl.password = t == "password"
		if e.definite(st.width) {
			w = e.borderBoxW(st, e.px(st.width, avail), avail)
		}
		if !st.height.auto && !st.height.hasPct() {
			h = max(18, int(st.height.px))
			if !st.borderBox {
				p := e.pads(st, avail)
				h += p[0] + p[2]
			}
		}
		w = min(e.clampW(st, w, avail), max(40, avail-m[1]-m[3]))
		e.addField(fl)
		r := run{kind: runField, w: w, h: h, fld: fl}
		return item{kind: itemAtomic, r: r, w: w + m[1] + m[3], h: h + m[0] + m[2], top: h - 8 + m[0], bot: 8 + m[2], offX: m[3], offY: m[0]}, true
	}
	return item{}, false
}

// failed says whether an <img>'s picture couldn't be had.
func (e *engine) failed(n *html.Node) bool {
	src := e.imageSource(n)
	if src == "" {
		return true
	}
	img, have := e.images.got[src]
	return have && img == nil
}

// imageSource picks the picture to show for an <img> (its srcset, a <picture>'s sources, and the
// attributes lazy-loading scripts use).
func (e *engine) imageSource(n *html.Node) string {
	pick := ""
	if p := elemParent(n); p != nil && p.Data == "picture" {
		for s := p.FirstChild; s != nil && s != n; s = s.NextSibling {
			if s.Type != html.ElementNode || s.Data != "source" {
				continue
			}
			t := strings.ToLower(attr(s, "type"))
			if t != "" && t != "image/png" && t != "image/jpeg" && t != "image/gif" && t != "image/webp" && t != "image/svg+xml" && t != "image/jpg" {
				continue
			}
			if m := attr(s, "media"); m != "" && !mediaListOK(m, e.vw, e.vh) {
				continue
			}
			set := attr(s, "srcset")
			if set == "" {
				set = attr(s, "data-srcset")
			}
			if c := e.fromSrcset(set); c != "" {
				pick = c
				break
			}
		}
	}
	if pick == "" {
		for _, k := range []string{"data-src", "data-lazy-src", "data-original", "data-url", "data-hi-res-src", "data-lazy"} {
			if v := strings.TrimSpace(attr(n, k)); v != "" && !strings.HasPrefix(v, "data:") {
				pick = v
				break
			}
		}
	}
	if pick == "" {
		for _, k := range []string{"data-srcset", "data-lazy-srcset", "srcset"} {
			if c := e.fromSrcset(attr(n, k)); c != "" {
				pick = c
				break
			}
		}
	}
	if pick == "" {
		pick = strings.TrimSpace(attr(n, "src"))
	}
	if pick == "" {
		return ""
	}
	if strings.HasPrefix(pick, "data:") {
		return pick
	}
	u, err := e.base.Parse(pick)
	if err != nil {
		return ""
	}
	return u.String()
}

// fromSrcset picks from a srcset the picture nearest the width it'd be shown at (up to the window).
func (e *engine) fromSrcset(set string) string {
	set = strings.TrimSpace(set)
	if set == "" {
		return ""
	}
	type cand struct {
		u string
		w float64
	}
	var cs []cand
	for _, part := range splitSrcset(set) {
		f := strings.Fields(part)
		if len(f) == 0 || strings.HasPrefix(f[0], "data:") {
			continue
		}
		c := cand{u: f[0], w: 1}
		if len(f) > 1 {
			d := f[1]
			if v, err := strconv.ParseFloat(d[:len(d)-1], 64); err == nil {
				if strings.HasSuffix(d, "w") {
					c.w = v
				} else if strings.HasSuffix(d, "x") {
					c.w = v * 10000 // densities: the lowest wins below
				}
			}
		}
		low := strings.ToLower(c.u)
		if strings.Contains(low, ".avif") || strings.Contains(low, ".jxl") {
			continue
		}
		cs = append(cs, c)
	}
	if len(cs) == 0 {
		return ""
	}
	sort.Slice(cs, func(i, j int) bool { return cs[i].w < cs[j].w })
	target := float64(min(e.vw, 1100))
	for _, c := range cs {
		if c.w >= target || c.w >= 10000 {
			return c.u
		}
	}
	return cs[len(cs)-1].u
}

// splitSrcset splits at the commas between candidates (not the ones inside URLs).
func splitSrcset(s string) []string {
	var out []string
	start := 0
	for i := 0; i < len(s); i++ {
		if s[i] == ',' && (i+1 >= len(s) || s[i+1] == ' ' || s[i+1] == '\n') {
			out = append(out, s[start:i])
			start = i + 1
		}
	}
	return append(out, s[start:])
}

// pictureSize works out how big a picture is shown.
func (e *engine) pictureSize(n *html.Node, st *cstyle, img image.Image, avail int) (int, int) {
	nw, nh := 0.0, 0.0
	if img != nil {
		b := img.Bounds()
		nw, nh = float64(b.Dx()), float64(b.Dy())
	}
	ratio := 0.0
	if nw > 0 && nh > 0 {
		ratio = nw / nh
	}
	if st.ratio > 0 {
		ratio = st.ratio
	}
	if ratio == 0 {
		aw, _ := strconv.ParseFloat(attr(n, "width"), 64)
		ah, _ := strconv.ParseFloat(attr(n, "height"), 64)
		if aw > 0 && ah > 0 {
			ratio = aw / ah
		}
	}
	w, h := -1.0, -1.0
	if e.definite(st.width) {
		w = float64(e.px(st.width, avail))
	}
	if !st.height.auto && !st.height.hasPct() {
		h = st.height.px
	}
	switch {
	case w < 0 && h < 0:
		if img == nil {
			return 0, 0
		}
		w, h = nw, nh
	case w < 0:
		if ratio > 0 {
			w = h * ratio
		} else {
			w = nw
		}
	case h < 0:
		if ratio > 0 {
			h = w / ratio
		} else if img == nil {
			return 0, 0
		} else {
			h = nh
		}
	}
	maxW := float64(avail)
	if e.definite(st.maxW) {
		maxW = math.Min(maxW, float64(e.px(st.maxW, avail)))
	} else if avail >= 1<<19 {
		maxW = math.Inf(1)
	}
	if w > maxW && maxW > 0 {
		if ratio > 0 {
			h = maxW / ratio
		} else {
			h = h * maxW / w
		}
		w = maxW
	}
	if !st.maxH.auto && !st.maxH.hasPct() && h > st.maxH.px {
		if ratio > 0 {
			w = st.maxH.px * ratio
		}
		h = st.maxH.px
	}
	if (w > 0 && w <= 2) || (h > 0 && h <= 2) {
		return 0, 0 // tracking pixels and spacers
	}
	return int(math.Round(w)), int(math.Round(h))
}

// ---- flex ----

type flexItem struct {
	n      *html.Node
	st     *cstyle
	m      [4]int
	base   int
	minW   int
	w      int
	grow   float64
	shrink float64
	h      int
	from   int // its runs
	to     int
	box    int // its background run, or -1
	y      int
}

// flexChildren are a flex or grid container's items (text in it becomes items too).
func (e *engine) flexChildren(n *html.Node, st *cstyle) []*flexItem {
	var items []*flexItem
	var add func(*html.Node)
	add = func(n *html.Node) {
		for c := n.FirstChild; c != nil; c = c.NextSibling {
			switch c.Type {
			case html.TextNode:
				if strings.TrimSpace(c.Data) == "" {
					continue
				}
				anon := &html.Node{Type: html.ElementNode, Data: "span"}
				anon.AppendChild(&html.Node{Type: html.TextNode, Data: c.Data})
				ast := st.inherit()
				ast.display = "block"
				e.styles[anon] = ast
				items = append(items, &flexItem{n: anon, st: ast})
			case html.ElementNode:
				cst := e.styles[c]
				if e.skipped(c, cst) {
					continue
				}
				if cst.display == "contents" {
					add(c)
					continue
				}
				b := *cst
				switch b.display {
				case "inline", "inline-block", "list-item", "table-cell", "table-row":
					if b.display != "list-item" {
						b.display = "block"
					}
				case "inline-flex":
					b.display = "flex"
				case "inline-grid":
					b.display = "grid"
				case "inline-table":
					b.display = "table"
				}
				b.float = ""
				items = append(items, &flexItem{n: c, st: &b})
			}
		}
	}
	add(n)
	sort.SliceStable(items, func(i, j int) bool { return items[i].st.order < items[j].st.order })
	return items
}

// layItem lays an item out at (x, y), w wide, noting where its runs are.
func (e *engine) layItem(it *flexItem, x, y, w int, ctx ictx) {
	it.from = len(e.runs)
	if replaced(it.n) {
		it.h = e.blockReplaced(it.n, it.st, x, y, w, ctx)
		it.box = -1
	} else {
		it.box = -1
		if paints(it.st) && !it.st.hidden {
			it.box = it.from
		}
		it.h = e.layoutBlock(it.n, it.st, x, y, w, ctx, 0)
	}
	it.to = len(e.runs)
	it.y = y
}

// alignItem moves or stretches an item in a line `cross` tall.
func (e *engine) alignItem(it *flexItem, align string, cross int) {
	if it.st.alignSelf != "" && it.st.alignSelf != "auto" {
		align = it.st.alignSelf
	}
	room := cross - it.h - it.m[0] - it.m[2]
	if room <= 0 {
		return
	}
	switch align {
	case "center":
		e.shiftRuns(it.from, it.to, 0, room/2)
	case "flex-end", "end", "self-end", "last baseline":
		e.shiftRuns(it.from, it.to, 0, room)
	case "flex-start", "start", "self-start", "baseline", "first baseline":
	default: // stretch
		if it.st.height.auto && it.box >= 0 && it.box < len(e.runs) {
			e.runs[it.box].h += room
			for i := it.from; i < it.to; i++ {
				if e.runs[i].kind == runHit && e.runs[i].y == e.runs[it.box].y {
					e.runs[i].h = e.runs[it.box].h
				}
			}
		}
	}
}

func (e *engine) flexRow(n *html.Node, st *cstyle, x, y, w int, ctx ictx) int {
	items := e.flexChildren(n, st)
	gap := e.px(st.colGap, w)
	rowGap := e.px(st.rowGap, w)
	for _, it := range items {
		it.m = e.margins(it.st, w)
		ist := it.st
		switch {
		case e.definite(ist.basis) && !(ist.basis.px == 0 && ist.basis.pct == 0 && ist.grow == 0):
			it.base = e.borderBoxW(ist, e.px(ist.basis, w), w)
		case e.definite(ist.width):
			it.base = e.borderBoxW(ist, e.px(ist.width, w), w)
		default:
			it.base = e.intrinsic(it.n, ist, false)
		}
		it.base = e.clampW(ist, it.base, w)
		it.minW = 0
		if !ist.overflowX {
			it.minW = e.intrinsic(it.n, ist, true)
			if e.definite(ist.width) {
				it.minW = min(it.minW, it.base)
			}
		}
		if e.definite(ist.minW) {
			it.minW = e.borderBoxW(ist, e.px(ist.minW, w), w)
		}
		it.grow, it.shrink = ist.grow, ist.shrink
	}
	// Into lines.
	var lines [][]*flexItem
	var cur []*flexItem
	used := 0
	for _, it := range items {
		size := it.base + it.m[1] + it.m[3]
		if st.flexWrap && len(cur) > 0 && used+gap+size > w {
			lines = append(lines, cur)
			cur, used = nil, 0
		}
		if len(cur) > 0 {
			used += gap
		}
		used += size
		cur = append(cur, it)
	}
	if len(cur) > 0 {
		lines = append(lines, cur)
	}
	cy := y
	for li, line := range lines {
		sum := gap * (len(line) - 1)
		growSum, shrinkSum := 0.0, 0.0
		for _, it := range line {
			it.w = it.base
			sum += it.base + it.m[1] + it.m[3]
			growSum += it.grow
			shrinkSum += it.shrink * float64(it.base)
		}
		free := w - sum
		if e.measuring > 0 && w >= 1<<19 {
			free = 0
		}
		if free > 0 && growSum > 0 {
			for _, it := range line {
				it.w = e.clampW(it.st, it.base+int(float64(free)*it.grow/math.Max(1, growSum)), w)
			}
		} else if free < 0 && shrinkSum > 0 {
			for _, it := range line {
				cut := int(float64(-free) * it.shrink * float64(it.base) / shrinkSum)
				it.w = max(it.minW, it.base-cut)
			}
		}
		total := gap * (len(line) - 1)
		autos := 0
		for _, it := range line {
			total += it.w + it.m[1] + it.m[3]
			if it.st.margin[1].auto {
				autos++
			}
			if it.st.margin[3].auto {
				autos++
			}
		}
		left := max(0, w-total)
		if e.measuring > 0 && w >= 1<<19 {
			left = 0
		}
		start, between := 0, gap
		if autos == 0 {
			switch st.justify {
			case "center":
				start = left / 2
			case "flex-end", "end", "right":
				start = left
			case "space-between":
				if len(line) > 1 {
					between += left / (len(line) - 1)
				}
			case "space-around":
				between += left / len(line)
				start = left / len(line) / 2
			case "space-evenly":
				between += left / (len(line) + 1)
				start = left / (len(line) + 1)
			}
		}
		autoShare := 0
		if autos > 0 {
			autoShare = left / autos
		}
		cx := x + start
		cross := 0
		for _, it := range line {
			if it.st.margin[3].auto {
				cx += autoShare
			}
			e.layItem(it, cx+it.m[3], cy+it.m[0], it.w, ctx)
			cx += it.w + it.m[1] + it.m[3] + between
			if it.st.margin[1].auto {
				cx += autoShare
			}
			cross = max(cross, it.h+it.m[0]+it.m[2])
		}
		if !st.height.auto && !st.height.hasPct() && len(lines) == 1 {
			hh := int(st.height.px)
			if st.borderBox {
				p, b := e.pads(st, w), borders(st)
				hh -= p[0] + p[2] + b[0] + b[2]
			}
			cross = max(cross, hh)
		}
		for _, it := range line {
			e.alignItem(it, st.alignIt, cross)
		}
		cy += cross
		if li < len(lines)-1 {
			cy += rowGap
		}
	}
	return cy - y
}

func (e *engine) flexColumn(n *html.Node, st *cstyle, x, y, w int, ctx ictx) int {
	items := e.flexChildren(n, st)
	gap := e.px(st.rowGap, w)
	cy := y
	for i, it := range items {
		it.m = e.margins(it.st, w)
		align := st.alignIt
		if it.st.alignSelf != "" && it.st.alignSelf != "auto" {
			align = it.st.alignSelf
		}
		var iw int
		if e.definite(it.st.width) {
			iw = e.clampW(it.st, e.borderBoxW(it.st, e.px(it.st.width, w), w), w)
		} else if align == "" || align == "normal" || align == "stretch" {
			iw = e.clampW(it.st, w-it.m[1]-it.m[3], w)
		} else {
			iw = e.shrinkToFit(it.n, it.st, w-it.m[1]-it.m[3], w)
		}
		off := it.m[3]
		switch {
		case it.st.margin[3].auto && it.st.margin[1].auto:
			off = (w - iw) / 2
		case align == "center":
			off = (w - iw - it.m[1] - it.m[3]) / 2
		case align == "flex-end" || align == "end":
			off = w - iw - it.m[1]
		}
		cy += it.m[0]
		e.layItem(it, x+max(0, off), cy, iw, ctx)
		cy += it.h + it.m[2]
		if i < len(items)-1 {
			cy += gap
		}
	}
	h := cy - y
	if !st.height.auto && !st.height.hasPct() && (st.justify == "center" || st.justify == "flex-end" || st.justify == "end") {
		hh := int(st.height.px)
		if room := hh - h; room > 0 && len(items) > 0 {
			d := room
			if st.justify == "center" {
				d = room / 2
			}
			e.shiftRuns(items[0].from, items[len(items)-1].to, 0, d)
		}
	}
	return h
}

// ---- grid ----

// lineNames are a grid's named column lines ([name] in grid-template-columns): name -> line (0-based).
func lineNames(spec string) map[string]int {
	names := map[string]int{}
	track := 0
	for _, t := range fields(spec) {
		if strings.HasPrefix(t, "[") {
			for _, n := range strings.Fields(strings.Trim(t, "[]")) {
				names[n] = track
			}
			continue
		}
		if strings.HasPrefix(t, "repeat(") {
			inner := strings.TrimSuffix(t[7:], ")")
			if k := strings.IndexByte(inner, ','); k >= 0 {
				if n, err := strconv.Atoi(strings.TrimSpace(inner[:k])); err == nil {
					reps := 0
					for _, r := range fields(inner[k+1:]) {
						if !strings.HasPrefix(r, "[") {
							reps++
						}
					}
					track += n * reps
					continue
				}
			}
			track++
			continue
		}
		track++
	}
	return names
}

// tracks works out a grid's column widths from grid-template-columns.
func (e *engine) tracks(st *cstyle, w, gap int) []int {
	spec := strings.TrimSpace(st.gridCols)
	if spec == "" || spec == "none" {
		return []int{w}
	}
	var toks []string
	for _, t := range fields(spec) {
		if strings.HasPrefix(t, "[") {
			continue // line names
		}
		if strings.HasPrefix(t, "repeat(") {
			inner := strings.TrimSuffix(t[7:], ")")
			k := strings.IndexByte(inner, ',')
			if k < 0 {
				continue
			}
			count, what := strings.TrimSpace(inner[:k]), strings.TrimSpace(inner[k+1:])
			reps := fields(what)
			n, err := strconv.Atoi(count)
			if err != nil { // auto-fill, auto-fit: as many as fit at their smallest
				least := 0.0
				for _, r := range reps {
					least += e.trackMin(r, st, w)
				}
				if least <= 0 {
					least = 200
				}
				n = max(1, int((float64(w)+float64(gap))/(least+float64(gap))))
			}
			for i := 0; i < min(n, 24); i++ {
				toks = append(toks, reps...)
			}
			continue
		}
		toks = append(toks, t)
	}
	if len(toks) == 0 {
		return []int{w}
	}
	widths := make([]float64, len(toks))
	fixed, frs := float64(gap*(len(toks)-1)), 0.0
	for i, t := range toks {
		if f, ok := frValue(t); ok {
			frs += f
			widths[i] = -f
			continue
		}
		if strings.HasPrefix(t, "minmax(") {
			args := splitTop(strings.TrimSuffix(t[7:], ")"), ',')
			if len(args) == 2 {
				if f, ok := frValue(strings.TrimSpace(args[1])); ok {
					frs += f
					widths[i] = -f
					continue
				}
				t = strings.TrimSpace(args[1])
			}
		}
		if l, ok := parseLength(t, st.fontSize, e.env); ok && !l.auto {
			widths[i] = l.of(float64(w))
			fixed += widths[i]
			continue
		}
		frs++ // auto, min-content...: a share of what's left
		widths[i] = -1
	}
	out := make([]int, len(toks))
	rest := math.Max(0, float64(w)-fixed)
	for i, v := range widths {
		if v < 0 {
			out[i] = int(rest * -v / math.Max(frs, 1e-9))
		} else {
			out[i] = int(v)
		}
	}
	return out
}

func frValue(t string) (float64, bool) {
	if !strings.HasSuffix(t, "fr") {
		return 0, false
	}
	f, err := strconv.ParseFloat(strings.TrimSuffix(t, "fr"), 64)
	return f, err == nil
}

func (e *engine) trackMin(t string, st *cstyle, w int) float64 {
	if strings.HasPrefix(t, "minmax(") {
		args := splitTop(strings.TrimSuffix(t[7:], ")"), ',')
		t = strings.TrimSpace(args[0])
	}
	if l, ok := parseLength(t, st.fontSize, e.env); ok && !l.auto {
		return l.of(float64(w))
	}
	return 0
}

// gridLine reads a grid-column or grid-row value: the track it starts at (0-based, -1: auto)
// and how many it spans.
func gridLine(v string, tracks int, names map[string]int) (start, span int) {
	v = strings.TrimSpace(v)
	start, span = -1, 1
	if v == "" || v == "auto" {
		return
	}
	parts := strings.Split(v, "/")
	// Named lines: "content" (content-start to content-end), "a / b".
	line := func(t string, end bool) (int, bool) {
		t = strings.TrimSpace(t)
		if n, ok := names[t]; ok {
			return n, true
		}
		suffix := "-start"
		if end {
			suffix = "-end"
		}
		n, ok := names[t+suffix]
		return n, ok
	}
	if a, ok := line(parts[0], false); ok {
		b := -1
		if len(parts) >= 2 {
			if x, ok := line(parts[1], true); ok {
				b = x
			} else if x, err := strconv.Atoi(strings.TrimSpace(parts[1])); err == nil {
				if x < 0 {
					x = tracks + 2 + x
				}
				b = x - 1
			}
		} else if x, ok := line(parts[0], true); ok {
			b = x
		}
		if b > a {
			return a, b - a
		}
		return a, 1
	}
	first := strings.TrimSpace(parts[0])
	if strings.HasPrefix(first, "span ") {
		span, _ = strconv.Atoi(strings.TrimSpace(first[5:]))
		return -1, max(1, span)
	}
	a, err := strconv.Atoi(first)
	if err != nil {
		return
	}
	if a < 0 {
		a = tracks + 2 + a
	}
	start = max(0, a-1)
	if len(parts) >= 2 {
		second := strings.TrimSpace(parts[1])
		if strings.HasPrefix(second, "span ") {
			span, _ = strconv.Atoi(strings.TrimSpace(second[5:]))
		} else if b, err := strconv.Atoi(second); err == nil {
			if b < 0 {
				b = tracks + 2 + b
			}
			span = b - 1 - start
		}
	}
	return start, max(1, span)
}

func (e *engine) grid(n *html.Node, st *cstyle, x, y, w int, ctx ictx) int {
	items := e.flexChildren(n, st)
	gap := e.px(st.colGap, w)
	rowGap := e.px(st.rowGap, w)
	if e.measuring > 0 && w >= 1<<19 {
		// Measuring: as wide as its widest row of items side by side.
		cols := max(len(e.tracks(st, 1200, gap)), areaCols(st.areas))
		cx, best := 0, 0
		for i, it := range items {
			if i%cols == 0 {
				cx = 0
			}
			cx += e.intrinsic(it.n, it.st, false) + gap
			best = max(best, cx)
		}
		e.noteRight(x + best)
		return 0
	}
	widths := e.tracks(st, w, gap)
	if ac := areaCols(st.areas); ac > len(widths) && strings.TrimSpace(st.gridCols) == "" {
		widths = e.tracks(&cstyle{gridCols: strings.Repeat("1fr ", ac), fontSize: st.fontSize}, w, gap)
	}
	cols := len(widths)
	names := lineNames(st.gridCols)
	// Where each item goes: its named area, the lines it gives, or the next free cell.
	type cell struct{ row, col, span int }
	place := make([]cell, len(items))
	taken := map[[2]int]bool{}
	free := func(r, c, span int) bool {
		for k := c; k < c+span; k++ {
			if k >= cols || taken[[2]int{r, k}] {
				return false
			}
		}
		return true
	}
	take := func(r, c, span int) {
		for k := c; k < c+span; k++ {
			taken[[2]int{r, k}] = true
		}
	}
	var auto []int
	for i, it := range items {
		if name := it.st.gridArea; name != "" && len(st.areas) > 0 {
			found := false
			for r, row := range st.areas {
				for c, a := range row {
					if a == name {
						span := 1
						for c+span < len(row) && row[c+span] == name {
							span++
						}
						place[i] = cell{r, min(c, cols-1), max(1, min(span, cols-c))}
						take(r, place[i].col, place[i].span)
						found = true
						break
					}
				}
				if found {
					break
				}
			}
			if found {
				continue
			}
		}
		c, span := gridLine(it.st.gridCol, cols, names)
		r, _ := gridLine(it.st.gridRow, 64, nil)
		span = min(span, cols)
		if c >= 0 && c+span > cols {
			c = max(0, cols-span)
		}
		if r >= 0 && c >= 0 {
			place[i] = cell{r, c, span}
			take(r, c, span)
			continue
		}
		place[i] = cell{r, c, span}
		auto = append(auto, i)
	}
	rr, cc := 0, 0
	for _, i := range auto {
		p := place[i]
		if p.row >= 0 { // a row given, the column not
			for c := 0; c < cols; c++ {
				if free(p.row, c, p.span) {
					place[i] = cell{p.row, c, p.span}
					break
				}
			}
			take(place[i].row, place[i].col, p.span)
			continue
		}
		for !(free(rr, cc, p.span) && (p.col < 0 || p.col == cc)) {
			cc++
			if cc >= cols {
				cc = 0
				rr++
			}
			if rr > 10000 {
				break
			}
		}
		place[i] = cell{rr, cc, p.span}
		take(rr, cc, p.span)
		cc += p.span
	}
	for i := range place {
		p := &place[i]
		p.span = max(1, min(p.span, cols))
		p.col = max(0, min(p.col, cols-p.span))
		p.row = max(0, p.row)
	}
	// Row by row.
	order := make([]int, len(items))
	for i := range order {
		order[i] = i
	}
	sort.SliceStable(order, func(a, b int) bool {
		pa, pb := place[order[a]], place[order[b]]
		if pa.row != pb.row {
			return pa.row < pb.row
		}
		return pa.col < pb.col
	})
	colX := make([]int, cols+1)
	colX[0] = x
	for i, cw := range widths {
		colX[i+1] = colX[i] + cw + gap
	}
	cy := y
	for k := 0; k < len(order); {
		row := place[order[k]].row
		var laid []*flexItem
		cross := 0
		for ; k < len(order) && place[order[k]].row == row; k++ {
			it, p := items[order[k]], place[order[k]]
			cw := colX[p.col+p.span] - colX[p.col] - gap
			it.m = e.margins(it.st, cw)
			iw := cw - it.m[1] - it.m[3]
			off := it.m[3]
			if e.definite(it.st.width) {
				iw = min(iw, e.clampW(it.st, e.borderBoxW(it.st, e.px(it.st.width, cw), cw), cw))
				if it.st.margin[3].auto && it.st.margin[1].auto {
					off = (cw - iw) / 2
				}
			}
			e.layItem(it, colX[p.col]+off, cy+it.m[0], max(0, iw), ctx)
			laid = append(laid, it)
			cross = max(cross, it.h+it.m[0]+it.m[2])
		}
		for _, it := range laid {
			e.alignItem(it, st.alignIt, cross)
		}
		if cross > 0 {
			cy += cross + rowGap
		}
	}
	if cy > y {
		cy -= rowGap
	}
	return cy - y
}

func areaCols(a [][]string) int {
	n := 0
	for _, r := range a {
		n = max(n, len(r))
	}
	return n
}

// ---- tables ----

type tableCell struct {
	n    *html.Node
	st   *cstyle
	span int
	col  int
}

func (e *engine) tableRows(n *html.Node) (caption []*html.Node, rows [][]*tableCell) {
	var addRow func(tr *html.Node)
	addRow = func(tr *html.Node) {
		var cells []*tableCell
		col := 0
		for c := tr.FirstChild; c != nil; c = c.NextSibling {
			if c.Type != html.ElementNode {
				continue
			}
			cst := e.styles[c]
			if e.skipped(c, cst) {
				continue
			}
			span, _ := strconv.Atoi(attr(c, "colspan"))
			span = max(1, min(span, 50))
			cells = append(cells, &tableCell{n: c, st: cst, span: span, col: col})
			col += span
		}
		rows = append(rows, cells)
	}
	var walk func(*html.Node)
	walk = func(p *html.Node) {
		for c := p.FirstChild; c != nil; c = c.NextSibling {
			if c.Type != html.ElementNode {
				continue
			}
			cst := e.styles[c]
			if e.skipped(c, cst) {
				continue
			}
			switch cst.display {
			case "table-row":
				addRow(c)
			case "table-row-group", "table-header-group", "table-footer-group":
				walk(c)
			case "table-cell":
				// Cells without a row: a row of their own.
				addRow(&html.Node{Type: html.ElementNode, Data: "tr", FirstChild: nil})
				rows[len(rows)-1] = append(rows[len(rows)-1], &tableCell{n: c, st: cst, span: 1})
			default:
				caption = append(caption, c)
			}
		}
	}
	walk(n)
	return caption, rows
}

func (e *engine) table(n *html.Node, st *cstyle, x, y, w int, ctx ictx) int {
	caption, rows := e.tableRows(n)
	cy := y
	for _, c := range caption {
		cst := e.styles[c]
		bw, ml := e.blockBox(cst, w)
		cy += e.layoutBlock(c, cst, x+ml, cy, bw, ctx, 0)
	}
	cols := 0
	for _, r := range rows {
		if len(r) > 0 {
			last := r[len(r)-1]
			cols = max(cols, last.col+last.span)
		}
	}
	if cols == 0 {
		return cy - y
	}
	cellpad := -1
	if v, err := strconv.Atoi(attr(n, "cellpadding")); err == nil {
		cellpad = v
	}
	minW := make([]int, cols)
	maxW := make([]int, cols)
	for _, r := range rows {
		for _, c := range r {
			if cellpad >= 0 && st.display == "table" {
				for i := range c.st.padding {
					c.st.padding[i] = pxLen(float64(cellpad))
				}
			}
			if c.span != 1 || c.col >= cols {
				continue
			}
			minW[c.col] = max(minW[c.col], e.intrinsic(c.n, c.st, true))
			mx := e.intrinsic(c.n, c.st, false)
			if e.definite(c.st.width) {
				mx = max(mx, e.borderBoxW(c.st, e.px(c.st.width, w), w))
			}
			maxW[c.col] = max(maxW[c.col], mx)
		}
	}
	sumMin, sumMax := 0, 0
	for i := range minW {
		maxW[i] = max(maxW[i], minW[i])
		sumMin += minW[i]
		sumMax += maxW[i]
	}
	tw := w
	fixedWidth := e.definite(st.width)
	widths := make([]int, cols)
	switch {
	case e.measuring > 0 && w >= 1<<19:
		copy(widths, maxW)
	case sumMax <= tw && !fixedWidth:
		copy(widths, maxW)
	case sumMax <= tw:
		extra := tw - sumMax
		for i := range widths {
			widths[i] = maxW[i] + extra*maxW[i]/max(1, sumMax)
		}
	case sumMin >= tw:
		copy(widths, minW)
	default:
		room := tw - sumMin
		for i := range widths {
			widths[i] = minW[i] + room*(maxW[i]-minW[i])/max(1, sumMax-sumMin)
		}
	}
	colX := make([]int, cols+1)
	colX[0] = x
	for i, cw := range widths {
		colX[i+1] = colX[i] + cw
	}
	e.noteRight(colX[cols])
	for _, r := range rows {
		var laid []*flexItem
		cross := 0
		for _, c := range r {
			if c.col >= cols {
				continue
			}
			end := min(cols, c.col+c.span)
			cw := colX[end] - colX[c.col]
			cst := *c.st
			cst.display = "block"
			it := &flexItem{n: c.n, st: &cst}
			e.layItem(it, colX[c.col], cy, cw, ctx)
			laid = append(laid, it)
			cross = max(cross, it.h)
		}
		for _, it := range laid {
			align := "stretch"
			switch it.st.vAlign {
			case "middle", "":
				if it.box >= 0 {
					e.runs[it.box].h = cross
				}
				if room := cross - it.h; room > 0 {
					for i := it.from; i < it.to; i++ {
						if i != it.box {
							e.runs[i].y += room / 2
							e.runs[i].base += room / 2
						}
					}
				}
				continue
			case "bottom":
				align = "flex-end"
			}
			e.alignItem(it, align, cross)
			if it.box >= 0 {
				e.runs[it.box].h = max(e.runs[it.box].h, cross)
			}
		}
		cy += cross
	}
	return cy - y
}
