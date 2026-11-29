package main

// CSS: style sheets parsed into rules, selectors matched against the page's elements, and the
// cascade (user agent sheet, the page's sheets, style="" attributes) worked out per element.
//
// It reads selectors (type, .class, #id, [attr], combinators, :first-child and friends, :not,
// :is, :where), @media (by the window's width), @supports, @layer and @import, custom properties
// and var(). Dynamic states (:hover, :focus...) and ::before/::after never match.

import (
	"net/url"
	"sort"
	"strconv"
	"strings"

	"golang.org/x/net/html"
)

type decl struct {
	prop, val string
	important bool
}

type rule struct {
	sel   *complexSel
	spec  int
	order int
	media string // "" or the @media condition it sits in ("a and b" for nested ones, joined with "&&")
	decls []decl
}

type sheet struct {
	byID, byClass, byTag map[string][]*rule
	other                []*rule
	imports              []string
	count                int
	base                 *url.URL
	ua                   bool // the browser's own (weaker than any of the page's)
}

func newSheet() *sheet {
	return &sheet{byID: map[string][]*rule{}, byClass: map[string][]*rule{}, byTag: map[string][]*rule{}}
}

// ---- selectors ----

type attrSel struct {
	name, op, val string // op: "" (present), "=", "~=", "|=", "^=", "$=", "*="
}

type pseudo struct {
	name string
	arg  []*complexSel // :not, :is, :where
	a, b int           // :nth-child(an+b)
}

type compound struct {
	tag     string // "" or "*": any
	id      string
	classes []string
	attrs   []attrSel
	pseudos []pseudo
	never   bool // has something that never matches here (:hover, ::before...)
}

type complexSel struct {
	parts []compound // left to right
	combs []byte     // combs[i] joins parts[i] and parts[i+1]: ' ', '>', '+', '~'
}

func (s *complexSel) specificity() int {
	spec := 0
	for _, p := range s.parts {
		if p.id != "" {
			spec += 10000
		}
		spec += 100 * (len(p.classes) + len(p.attrs))
		for _, ps := range p.pseudos {
			switch ps.name {
			case "where":
			case "not", "is":
				best := 0
				for _, a := range ps.arg {
					best = max(best, a.specificity())
				}
				spec += best
			default:
				spec += 100
			}
		}
		if p.tag != "" && p.tag != "*" {
			spec++
		}
	}
	return spec
}

// splitTop splits s at sep where it's not inside (), [] or quotes.
func splitTop(s string, sep byte) []string {
	var out []string
	depth := 0
	var quote byte
	start := 0
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch {
		case quote != 0:
			if c == '\\' {
				i++
			} else if c == quote {
				quote = 0
			}
		case c == '"' || c == '\'':
			quote = c
		case c == '(' || c == '[':
			depth++
		case c == ')' || c == ']':
			depth--
		case c == sep && depth == 0:
			out = append(out, s[start:i])
			start = i + 1
		}
	}
	return append(out, s[start:])
}

func isIdent(c byte) bool {
	return c == '-' || c == '_' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c >= 0x80 || c == '\\'
}

func readIdent(s string, i int) (string, int) {
	start := i
	var b strings.Builder
	for i < len(s) && isIdent(s[i]) {
		if s[i] == '\\' && i+1 < len(s) {
			b.WriteByte(s[i+1])
			i += 2
			continue
		}
		b.WriteByte(s[i])
		i++
	}
	if b.Len() == i-start {
		return s[start:i], i
	}
	return b.String(), i
}

// parseSelector reads one complex selector; nil if it isn't one this understands.
func parseSelector(s string) *complexSel {
	s = strings.TrimSpace(s)
	if s == "" {
		return nil
	}
	sel := &complexSel{}
	i := 0
	for i < len(s) {
		var c compound
		start := i
		for i < len(s) {
			ch := s[i]
			switch {
			case ch == '*':
				c.tag = "*"
				i++
			case isIdent(ch) && i == start:
				var t string
				t, i = readIdent(s, i)
				c.tag = strings.ToLower(t)
			case ch == '#':
				c.id, i = readIdent(s, i+1)
			case ch == '.':
				var cl string
				cl, i = readIdent(s, i+1)
				c.classes = append(c.classes, cl)
			case ch == '[':
				end := strings.IndexByte(s[i:], ']')
				if end < 0 {
					return nil
				}
				c.attrs = append(c.attrs, parseAttrSel(s[i+1:i+end]))
				i += end + 1
			case ch == ':':
				elem := i+1 < len(s) && s[i+1] == ':'
				if elem {
					i++
				}
				var name string
				name, i = readIdent(s, i+1)
				name = strings.ToLower(name)
				arg := ""
				if i < len(s) && s[i] == '(' {
					depth, j := 0, i
					for ; j < len(s); j++ {
						if s[j] == '(' {
							depth++
						} else if s[j] == ')' {
							depth--
							if depth == 0 {
								break
							}
						}
					}
					if j >= len(s) {
						return nil
					}
					arg = s[i+1 : j]
					i = j + 1
				}
				if elem {
					c.never = true
					continue
				}
				ps := pseudo{name: name}
				switch name {
				case "not", "is", "where", "matches", "any", "-webkit-any":
					if name != "not" && name != "where" {
						ps.name = "is"
					}
					for _, part := range splitTop(arg, ',') {
						if sub := parseSelector(part); sub != nil {
							ps.arg = append(ps.arg, sub)
						}
					}
				case "nth-child", "nth-of-type", "nth-last-child":
					ps.a, ps.b = parseNth(arg)
				case "first-child", "last-child", "only-child", "first-of-type", "last-of-type", "root", "link", "any-link", "empty":
				case "hover", "focus", "active", "visited", "focus-within", "focus-visible", "checked", "target",
					"disabled", "placeholder-shown", "before", "after", "selection", "placeholder", "marker",
					"first-line", "first-letter", "has", "indeterminate", "invalid", "valid", "required", "open",
					"fullscreen", "modal", "popover-open", "autofill", "-webkit-autofill", "host", "state", "defined":
					c.never = true
				default:
					if strings.HasPrefix(name, "-") {
						c.never = true
					} else {
						c.never = true
					}
				}
				c.pseudos = append(c.pseudos, ps)
			default:
				goto done
			}
		}
	done:
		if i == start {
			return nil
		}
		sel.parts = append(sel.parts, c)
		// A combinator (or the end).
		j := i
		for j < len(s) && (s[j] == ' ' || s[j] == '\n' || s[j] == '\t' || s[j] == '\r') {
			j++
		}
		if j >= len(s) {
			break
		}
		comb := byte(' ')
		if s[j] == '>' || s[j] == '+' || s[j] == '~' {
			comb = s[j]
			j++
			for j < len(s) && (s[j] == ' ' || s[j] == '\n' || s[j] == '\t' || s[j] == '\r') {
				j++
			}
		} else if j == i {
			return nil // something this can't read
		}
		sel.combs = append(sel.combs, comb)
		i = j
	}
	if len(sel.parts) == 0 || len(sel.combs) != len(sel.parts)-1 {
		return nil
	}
	return sel
}

func parseAttrSel(s string) attrSel {
	s = strings.TrimSpace(s)
	// A trailing " i" (case-insensitive) is ignored.
	if strings.HasSuffix(s, " i") || strings.HasSuffix(s, " s") {
		s = strings.TrimSpace(s[:len(s)-2])
	}
	for _, op := range []string{"~=", "|=", "^=", "$=", "*=", "="} {
		if k := strings.Index(s, op); k > 0 {
			v := strings.TrimSpace(s[k+len(op):])
			v = strings.Trim(v, `"'`)
			return attrSel{name: strings.ToLower(strings.TrimSpace(s[:k])), op: op, val: v}
		}
	}
	return attrSel{name: strings.ToLower(s)}
}

func parseNth(s string) (int, int) {
	s = strings.ToLower(strings.ReplaceAll(s, " ", ""))
	if k := strings.Index(s, "of"); k > 0 {
		s = s[:k]
	}
	switch s {
	case "odd":
		return 2, 1
	case "even":
		return 2, 0
	}
	if k := strings.IndexByte(s, 'n'); k >= 0 {
		a := 1
		switch s[:k] {
		case "", "+":
		case "-":
			a = -1
		default:
			a, _ = strconv.Atoi(s[:k])
		}
		b, _ := strconv.Atoi(strings.TrimPrefix(s[k+1:], "+"))
		return a, b
	}
	b, _ := strconv.Atoi(s)
	return 0, b
}

func elemParent(n *html.Node) *html.Node {
	if p := n.Parent; p != nil && p.Type == html.ElementNode {
		return p
	}
	return nil
}

func prevElem(n *html.Node) *html.Node {
	for s := n.PrevSibling; s != nil; s = s.PrevSibling {
		if s.Type == html.ElementNode {
			return s
		}
	}
	return nil
}

func nextElem(n *html.Node) *html.Node {
	for s := n.NextSibling; s != nil; s = s.NextSibling {
		if s.Type == html.ElementNode {
			return s
		}
	}
	return nil
}

func hasClass(n *html.Node, cl string) bool {
	for _, f := range strings.Fields(attr(n, "class")) {
		if f == cl {
			return true
		}
	}
	return false
}

func attrOK(n *html.Node, a attrSel) bool {
	for _, at := range n.Attr {
		if at.Key != a.name {
			continue
		}
		v := at.Val
		switch a.op {
		case "":
			return true
		case "=":
			return v == a.val
		case "~=":
			for _, f := range strings.Fields(v) {
				if f == a.val {
					return true
				}
			}
			return false
		case "|=":
			return v == a.val || strings.HasPrefix(v, a.val+"-")
		case "^=":
			return a.val != "" && strings.HasPrefix(v, a.val)
		case "$=":
			return a.val != "" && strings.HasSuffix(v, a.val)
		case "*=":
			return a.val != "" && strings.Contains(v, a.val)
		}
	}
	return false
}

func nthOK(a, b, pos int) bool {
	if a == 0 {
		return pos == b
	}
	return (pos-b)%a == 0 && (pos-b)/a >= 0
}

func (c *compound) matches(n *html.Node) bool {
	if c.never {
		return false
	}
	if c.tag != "" && c.tag != "*" && n.Data != c.tag {
		return false
	}
	if c.id != "" && attr(n, "id") != c.id {
		return false
	}
	for _, cl := range c.classes {
		if !hasClass(n, cl) {
			return false
		}
	}
	for _, a := range c.attrs {
		if !attrOK(n, a) {
			return false
		}
	}
	for _, ps := range c.pseudos {
		switch ps.name {
		case "first-child":
			if prevElem(n) != nil {
				return false
			}
		case "last-child":
			if nextElem(n) != nil {
				return false
			}
		case "only-child":
			if prevElem(n) != nil || nextElem(n) != nil {
				return false
			}
		case "first-of-type", "last-of-type", "nth-of-type":
			pos, after := 1, 0
			for s := prevElem(n); s != nil; s = prevElem(s) {
				if s.Data == n.Data {
					pos++
				}
			}
			for s := nextElem(n); s != nil; s = nextElem(s) {
				if s.Data == n.Data {
					after++
				}
			}
			if ps.name == "first-of-type" && pos != 1 || ps.name == "last-of-type" && after != 0 ||
				ps.name == "nth-of-type" && !nthOK(ps.a, ps.b, pos) {
				return false
			}
		case "nth-child":
			pos := 1
			for s := prevElem(n); s != nil; s = prevElem(s) {
				pos++
			}
			if !nthOK(ps.a, ps.b, pos) {
				return false
			}
		case "nth-last-child":
			pos := 1
			for s := nextElem(n); s != nil; s = nextElem(s) {
				pos++
			}
			if !nthOK(ps.a, ps.b, pos) {
				return false
			}
		case "root":
			if elemParent(n) != nil {
				return false
			}
		case "link", "any-link":
			if n.Data != "a" || attr(n, "href") == "" {
				return false
			}
		case "empty":
			if n.FirstChild != nil {
				return false
			}
		case "not":
			for _, a := range ps.arg {
				if a.matches(n) {
					return false
				}
			}
		case "is", "where":
			ok := false
			for _, a := range ps.arg {
				if a.matches(n) {
					ok = true
					break
				}
			}
			if !ok {
				return false
			}
		}
	}
	return true
}

func (s *complexSel) matches(n *html.Node) bool {
	return s.matchFrom(len(s.parts)-1, n)
}

func (s *complexSel) matchFrom(i int, n *html.Node) bool {
	if !s.parts[i].matches(n) {
		return false
	}
	if i == 0 {
		return true
	}
	switch s.combs[i-1] {
	case '>':
		p := elemParent(n)
		return p != nil && s.matchFrom(i-1, p)
	case '+':
		p := prevElem(n)
		return p != nil && s.matchFrom(i-1, p)
	case '~':
		for p := prevElem(n); p != nil; p = prevElem(p) {
			if s.matchFrom(i-1, p) {
				return true
			}
		}
		return false
	default:
		for p := elemParent(n); p != nil; p = elemParent(p) {
			if s.matchFrom(i-1, p) {
				return true
			}
		}
		return false
	}
}

// ---- parsing sheets ----

func stripComments(s string) string {
	if !strings.Contains(s, "/*") {
		return s
	}
	var b strings.Builder
	for {
		i := strings.Index(s, "/*")
		if i < 0 {
			b.WriteString(s)
			return b.String()
		}
		b.WriteString(s[:i])
		j := strings.Index(s[i+2:], "*/")
		if j < 0 {
			return b.String()
		}
		s = s[i+2+j+2:]
	}
}

// block finds the end of the {...} block starting at s[i] == '{' (the index just after '}').
func blockEnd(s string, i int) int {
	depth := 0
	var quote byte
	for ; i < len(s); i++ {
		c := s[i]
		switch {
		case quote != 0:
			if c == '\\' {
				i++
			} else if c == quote {
				quote = 0
			}
		case c == '"' || c == '\'':
			quote = c
		case c == '{':
			depth++
		case c == '}':
			depth--
			if depth == 0 {
				return i + 1
			}
		}
	}
	return len(s)
}

// add parses CSS text into the sheet; url()s in it are taken relative to base.
func (sh *sheet) add(css string, base *url.URL, media string) {
	sh.base = base
	sh.parse(stripComments(css), media)
}

// absolute rewrites the url()s in a value to full addresses.
func (sh *sheet) absolute(v string) string {
	if sh.base == nil || !strings.Contains(v, "url(") {
		return v
	}
	var b strings.Builder
	for {
		i := strings.Index(v, "url(")
		if i < 0 {
			b.WriteString(v)
			return b.String()
		}
		j := strings.IndexByte(v[i:], ')')
		if j < 0 {
			b.WriteString(v)
			return b.String()
		}
		raw := strings.Trim(strings.TrimSpace(v[i+4:i+j]), `"'`)
		b.WriteString(v[:i])
		if u, err := sh.base.Parse(raw); err == nil && !strings.HasPrefix(raw, "data:") {
			raw = u.String()
		}
		b.WriteString(`url("` + raw + `")`)
		v = v[i+j+1:]
	}
}

func (sh *sheet) parse(s, media string) {
	i := 0
	for i < len(s) {
		// The prelude: up to '{' or ';'.
		j := i
		var quote byte
		depth := 0
		for j < len(s) {
			c := s[j]
			if quote != 0 {
				if c == '\\' {
					j++
				} else if c == quote {
					quote = 0
				}
			} else if c == '"' || c == '\'' {
				quote = c
			} else if c == '(' {
				depth++
			} else if c == ')' {
				depth--
			} else if depth <= 0 && (c == '{' || c == ';' || c == '}') {
				break
			}
			j++
		}
		prelude := strings.TrimSpace(s[i:j])
		if j >= len(s) {
			return
		}
		if s[j] == ';' || s[j] == '}' {
			if strings.HasPrefix(prelude, "@import") {
				if u := importURL(prelude); u != "" && sh.base != nil {
					if full, err := sh.base.Parse(u); err == nil {
						sh.imports = append(sh.imports, full.String())
					}
				}
			}
			i = j + 1
			continue
		}
		end := blockEnd(s, j)
		body := s[j+1 : max(j+1, end-1)]
		i = end
		if strings.HasPrefix(prelude, "@") {
			name := prelude[1:]
			if k := strings.IndexAny(name, " \t\n({"); k >= 0 {
				name = name[:k]
			}
			cond := strings.TrimSpace(prelude[1+len(name):])
			switch strings.ToLower(name) {
			case "media":
				m := cond
				if media != "" {
					m = media + "&&" + cond
				}
				sh.parse(body, m)
			case "supports":
				if !strings.HasPrefix(strings.ToLower(cond), "not") && !strings.Contains(cond, "selector(") {
					sh.parse(body, media)
				}
			case "layer", "document", "-moz-document", "container", "scope", "starting-style":
				if strings.ToLower(name) != "starting-style" {
					sh.parse(body, media)
				}
			}
			continue
		}
		decls := parseDecls(body)
		if len(decls) == 0 {
			continue
		}
		for k := range decls {
			decls[k].val = sh.absolute(decls[k].val)
		}
		for _, part := range splitTop(prelude, ',') {
			sel := parseSelector(part)
			if sel == nil {
				continue
			}
			never := false
			for _, p := range sel.parts {
				never = never || p.never
			}
			if never {
				continue
			}
			sh.count++
			r := &rule{sel: sel, spec: sel.specificity(), order: sh.count, media: media, decls: decls}
			last := sel.parts[len(sel.parts)-1]
			switch {
			case last.id != "":
				sh.byID[last.id] = append(sh.byID[last.id], r)
			case len(last.classes) > 0:
				sh.byClass[last.classes[0]] = append(sh.byClass[last.classes[0]], r)
			case last.tag != "" && last.tag != "*":
				sh.byTag[last.tag] = append(sh.byTag[last.tag], r)
			default:
				sh.other = append(sh.other, r)
			}
		}
	}
}

func importURL(prelude string) string {
	s := strings.TrimSpace(strings.TrimPrefix(prelude, "@import"))
	if strings.HasPrefix(s, "url(") {
		if k := strings.IndexByte(s, ')'); k > 0 {
			return strings.Trim(strings.TrimSpace(s[4:k]), `"'`)
		}
	}
	if len(s) > 0 && (s[0] == '"' || s[0] == '\'') {
		if k := strings.IndexByte(s[1:], s[0]); k >= 0 {
			return s[1 : 1+k]
		}
	}
	return ""
}

func parseDecls(body string) []decl {
	var out []decl
	for _, part := range splitTop(body, ';') {
		k := strings.IndexByte(part, ':')
		if k <= 0 {
			continue
		}
		prop := strings.TrimSpace(part[:k])
		val := strings.TrimSpace(part[k+1:])
		if strings.ContainsAny(prop, "{}") || strings.Contains(val, "{") {
			continue // a nested rule: not read
		}
		if !strings.HasPrefix(prop, "--") {
			prop = strings.ToLower(prop)
		}
		d := decl{prop: prop, val: val}
		if k := strings.LastIndex(strings.ToLower(val), "!important"); k >= 0 {
			d.val = strings.TrimSpace(val[:k])
			d.important = true
		}
		out = append(out, d)
	}
	return out
}

// ---- @media ----

// mediaOK says whether a media condition holds for a window this wide (and tall).
func mediaOK(m string, w, h int) bool {
	if m == "" {
		return true
	}
	for _, part := range strings.Split(m, "&&") {
		if !mediaListOK(part, w, h) {
			return false
		}
	}
	return true
}

func mediaListOK(list string, w, h int) bool {
	for _, q := range splitTop(list, ',') {
		if mediaQueryOK(strings.ToLower(strings.TrimSpace(q)), w, h) {
			return true
		}
	}
	return false
}

func mediaQueryOK(q string, w, h int) bool {
	neg := false
	if strings.HasPrefix(q, "not ") {
		neg = true
		q = strings.TrimSpace(q[4:])
	}
	q = strings.TrimPrefix(q, "only ")
	ok := true
	for _, term := range splitAnd(q) {
		term = strings.TrimSpace(term)
		if term == "" {
			continue
		}
		if !mediaTermOK(term, w, h) {
			ok = false
		}
	}
	return ok != neg
}

func splitAnd(q string) []string {
	var out []string
	depth, start := 0, 0
	for i := 0; i < len(q); i++ {
		switch q[i] {
		case '(':
			depth++
		case ')':
			depth--
		}
		if depth == 0 && strings.HasPrefix(q[i:], " and ") {
			out = append(out, q[start:i])
			start = i + 5
			i += 4
		}
	}
	return append(out, q[start:])
}

func mediaTermOK(t string, w, h int) bool {
	switch t {
	case "screen", "all":
		return true
	case "print", "speech", "tv", "handheld", "projection", "aural", "braille", "embossed", "tty":
		return false
	}
	if !strings.HasPrefix(t, "(") || !strings.HasSuffix(t, ")") {
		return false
	}
	t = strings.TrimSpace(t[1 : len(t)-1])
	if strings.HasPrefix(t, "not ") {
		return !mediaTermOK("("+t[4:]+")", w, h)
	}
	if strings.Contains(t, " or ") {
		for _, p := range strings.Split(t, " or ") {
			if mediaTermOK(strings.TrimSpace(p), w, h) || mediaTermOK("("+strings.TrimSpace(strings.Trim(p, "() "))+")", w, h) {
				return true
			}
		}
		return false
	}
	// Range syntax: (width >= 600px), (400px <= width <= 800px).
	if strings.ContainsAny(t, "<>=") && !strings.Contains(t, ":") {
		return rangeOK(t, w, h)
	}
	name, val := t, ""
	if k := strings.IndexByte(t, ':'); k >= 0 {
		name, val = strings.TrimSpace(t[:k]), strings.TrimSpace(t[k+1:])
	}
	px := func() float64 { return mediaLength(val) }
	switch name {
	case "min-width":
		return float64(w) >= px()
	case "max-width":
		return float64(w) <= px()
	case "min-height":
		return float64(h) >= px()
	case "max-height":
		return float64(h) <= px()
	case "width":
		return float64(w) == px()
	case "orientation":
		return (val == "landscape") == (w >= h)
	case "prefers-color-scheme":
		return val == "light"
	case "prefers-reduced-motion", "prefers-contrast", "forced-colors", "inverted-colors", "prefers-reduced-transparency":
		return val == "no-preference" || val == "none"
	case "hover", "any-hover":
		return val == "hover" || val == ""
	case "pointer", "any-pointer":
		return val == "fine" || val == ""
	case "color":
		return true
	case "min-resolution", "-webkit-min-device-pixel-ratio", "min--moz-device-pixel-ratio":
		return strings.HasPrefix(val, "1") && !strings.HasPrefix(val, "1.")
	case "max-resolution", "-webkit-max-device-pixel-ratio":
		return true
	case "display-mode":
		return val == "browser"
	case "scripting":
		return val == "none"
	}
	return false
}

func mediaLength(v string) float64 {
	v = strings.TrimSpace(v)
	num := strings.TrimRightFunc(v, func(r rune) bool { return r >= 'a' && r <= 'z' || r == '%' })
	unit := v[len(num):]
	f, err := strconv.ParseFloat(strings.TrimSpace(num), 64)
	if err != nil {
		return 0
	}
	switch unit {
	case "em", "rem":
		return f * 16
	}
	return f
}

func rangeOK(t string, w, h int) bool {
	// Split into tokens around the comparison operators.
	var toks []string
	cur := ""
	for i := 0; i < len(t); i++ {
		c := t[i]
		if c == '<' || c == '>' || c == '=' {
			if strings.TrimSpace(cur) != "" {
				toks = append(toks, strings.TrimSpace(cur))
			}
			op := string(c)
			if i+1 < len(t) && t[i+1] == '=' {
				op += "="
				i++
			}
			toks = append(toks, op)
			cur = ""
			continue
		}
		cur += string(c)
	}
	if strings.TrimSpace(cur) != "" {
		toks = append(toks, strings.TrimSpace(cur))
	}
	value := func(s string) float64 {
		switch s {
		case "width":
			return float64(w)
		case "height":
			return float64(h)
		}
		return mediaLength(s)
	}
	for i := 0; i+2 < len(toks); i += 2 {
		a, op, b := value(toks[i]), toks[i+1], value(toks[i+2])
		ok := false
		switch op {
		case "<":
			ok = a < b
		case "<=":
			ok = a <= b
		case ">":
			ok = a > b
		case ">=":
			ok = a >= b
		case "=":
			ok = a == b
		}
		if !ok {
			return false
		}
	}
	return true
}

// ---- the cascade ----

type matched struct {
	d      decl
	origin int // 0: the user agent's sheet (sheets[0]); 1: the page's
	spec   int
	order  int
}

// declsFor is every declaration that applies to n, in cascade order (later wins).
func declsFor(sheets []*sheet, n *html.Node, w, h int, hints []decl) []decl {
	var got []matched
	// Presentational attributes (width="", bgcolor=""...): the page's, below its own sheets.
	for i, d := range hints {
		got = append(got, matched{d, 1, -1, i})
	}
	for si, sh := range sheets {
		base := si << 24 // later sheets after earlier ones
		origin := 1
		if sh.ua {
			origin = 0
		}
		consider := func(rs []*rule) {
			for _, r := range rs {
				if mediaOK(r.media, w, h) && r.sel.matches(n) {
					for _, d := range r.decls {
						got = append(got, matched{d, origin, r.spec, base + r.order})
					}
				}
			}
		}
		if id := attr(n, "id"); id != "" {
			consider(sh.byID[id])
		}
		for _, cl := range strings.Fields(attr(n, "class")) {
			consider(sh.byClass[cl])
		}
		consider(sh.byTag[n.Data])
		consider(sh.other)
	}
	// The style attribute comes after the sheets.
	if s := attr(n, "style"); s != "" {
		for _, d := range parseDecls(s) {
			got = append(got, matched{d, 1, 1 << 20, 1 << 30})
		}
	}
	sort.SliceStable(got, func(i, j int) bool {
		a, b := got[i], got[j]
		if a.d.important != b.d.important {
			return !a.d.important
		}
		if a.origin != b.origin {
			return a.origin < b.origin == !a.d.important
		}
		if a.spec != b.spec {
			return a.spec < b.spec
		}
		return a.order < b.order
	})
	out := make([]decl, len(got))
	for i, m := range got {
		out[i] = m.d
	}
	return out
}
