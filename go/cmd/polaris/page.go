package main

// Fetching pages: HTML with its style sheets, pictures (PNG, JPEG, GIF, WebP, SVG, data: URLs) and
// plain text. Laying them out is layout.go's (with css.go and style.go); this file has what the
// page is when it's laid out: runs to draw, its forms, and where its pictures come from.

import (
	"bytes"
	"encoding/base64"
	"fmt"
	"image"
	_ "image/gif"
	_ "image/jpeg"
	_ "image/png"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"

	xdraw "golang.org/x/image/draw"
	_ "golang.org/x/image/webp"
	"golang.org/x/net/html"
	"golang.org/x/net/html/charset"

	"kernelproject2/ui"
)

// A request for a page: where, and (for a form sent with POST) what to send.
type request struct {
	u      *url.URL
	method string
	form   url.Values
}

// What a fetch brings back (made on another goroutine; laid out on the main one).
type fetched struct {
	url    *url.URL // where it ended up, after redirects
	doc    *html.Node
	sheets []*sheet // the user agent's, then the page's, in order
	text   string
	img    image.Image
	err    error
}

var client = &http.Client{Timeout: 30 * time.Second}

const userAgent = "Mozilla/5.0 (X11; Linux x86_64; KernelProject2) Polaris/0.3"

func get(u string, accept string, limit int64) ([]byte, string, *url.URL, error) {
	req, err := http.NewRequest("GET", u, nil)
	if err != nil {
		return nil, "", nil, err
	}
	req.Header.Set("User-Agent", userAgent)
	req.Header.Set("Accept", accept)
	resp, err := client.Do(req)
	if err != nil {
		return nil, "", nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 400 {
		return nil, "", resp.Request.URL, fmt.Errorf("%s", resp.Status)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, limit))
	return body, resp.Header.Get("Content-Type"), resp.Request.URL, err
}

func fetch(r request) fetched {
	u := r.u
	if u.Scheme == "about" {
		doc, _ := html.ParseWithOptions(strings.NewReader(startPage), html.ParseOptionEnableScripting(false))
		return withSheets(fetched{url: u, doc: doc})
	}
	var req *http.Request
	var err error
	if r.method == "POST" {
		req, err = http.NewRequest("POST", u.String(), strings.NewReader(r.form.Encode()))
		if req != nil {
			req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		}
	} else {
		req, err = http.NewRequest("GET", u.String(), nil)
	}
	if err != nil {
		return fetched{url: u, err: err}
	}
	req.Header.Set("User-Agent", userAgent)
	req.Header.Set("Accept", "text/html,text/plain;q=0.9,image/*;q=0.8,*/*;q=0.5")
	resp, err := client.Do(req)
	if err != nil {
		return fetched{url: u, err: err}
	}
	defer resp.Body.Close()
	final := resp.Request.URL
	body, err := io.ReadAll(io.LimitReader(resp.Body, 16<<20))
	if err != nil {
		return fetched{url: final, err: err}
	}
	ct := resp.Header.Get("Content-Type")
	switch {
	case strings.HasPrefix(ct, "image/"):
		img, err := decodeImage(body, ct)
		return fetched{url: final, img: img, err: err}
	case strings.HasPrefix(ct, "text/plain"):
		return fetched{url: final, text: string(body)}
	case strings.Contains(ct, "html") || ct == "" || strings.Contains(ct, "xml"):
		rd, err := charset.NewReader(bytes.NewReader(body), ct)
		if err != nil {
			rd = bytes.NewReader(body)
		}
		// Without scripts, as it is here: <noscript> holds what the page shows then.
		doc, err := html.ParseWithOptions(rd, html.ParseOptionEnableScripting(false))
		if err != nil {
			return fetched{url: final, err: err}
		}
		return withSheets(fetched{url: final, doc: doc})
	default:
		return fetched{url: final, err: fmt.Errorf("can't show %s (%d bytes)", ct, len(body))}
	}
}

var uaSheet = sync.OnceValue(func() *sheet {
	sh := newSheet()
	sh.ua = true
	sh.add(uaCSS, nil, "")
	return sh
})

var quirksSheet = sync.OnceValue(func() *sheet {
	sh := newSheet()
	sh.ua = true
	sh.add("table { text-align: start; white-space: normal; line-height: normal; font-weight: normal; font-size: medium; font-style: normal }", nil, "")
	return sh
})

// withSheets reads the page's <style>s and fetches its <link rel=stylesheet>s (and what they
// @import), and gets its buttons ready to be laid out.
func withSheets(f fetched) fetched {
	type slot struct {
		css   string
		url   *url.URL
		media string
		link  bool
	}
	var slots []*slot
	base := f.url
	var walk func(*html.Node)
	walk = func(n *html.Node) {
		if n.Type == html.ElementNode {
			switch n.Data {
			case "base":
				if h := attr(n, "href"); h != "" {
					if u, err := f.url.Parse(h); err == nil {
						base = u
					}
				}
			case "style":
				var b strings.Builder
				for c := n.FirstChild; c != nil; c = c.NextSibling {
					b.WriteString(c.Data)
				}
				if m := attr(n, "media"); m == "" || mediaListOK(m, 1000, 700) || strings.Contains(m, "width") {
					slots = append(slots, &slot{css: b.String(), url: base, media: attr(n, "media")})
				}
			case "link":
				rel := " " + strings.ToLower(attr(n, "rel")) + " "
				if strings.Contains(rel, " stylesheet ") && !strings.Contains(rel, " alternate ") {
					m := attr(n, "media")
					if m != "" && !strings.Contains(m, "width") && !mediaListOK(m, 1000, 700) {
						break
					}
					if u, err := base.Parse(attr(n, "href")); err == nil && attr(n, "href") != "" {
						slots = append(slots, &slot{url: u, media: m, link: true})
					}
				}
			case "input":
				// A button's label is its value: given as text, it's laid out like a <button>'s.
				if isButton(n) && n.FirstChild == nil {
					label := attr(n, "value")
					if label == "" {
						label = map[string]string{"reset": "Reset", "button": ""}[strings.ToLower(attr(n, "type"))]
						if label == "" && strings.ToLower(attr(n, "type")) != "button" {
							label = "Submit"
						}
					}
					n.AppendChild(&html.Node{Type: html.TextNode, Data: label})
				}
			}
		}
		for c := n.FirstChild; c != nil; c = c.NextSibling {
			walk(c)
		}
	}
	walk(f.doc)
	// Style sheets, eight at a time.
	sem := make(chan struct{}, 8)
	var wg sync.WaitGroup
	for _, s := range slots {
		if !s.link || len(slots) > 40 {
			continue
		}
		wg.Add(1)
		go func() {
			defer wg.Done()
			sem <- struct{}{}
			defer func() { <-sem }()
			body, _, final, err := get(s.url.String(), "text/css,*/*;q=0.1", 4<<20)
			if err == nil {
				s.css = string(body)
				if final != nil {
					s.url = final
				}
			}
		}()
	}
	wg.Wait()
	f.sheets = []*sheet{uaSheet()}
	// Without a doctype, a page is in quirks mode, where tables don't inherit some text styles.
	if f.doc.FirstChild == nil || f.doc.FirstChild.Type != html.DoctypeNode {
		f.sheets = append(f.sheets, quirksSheet())
	}
	for _, s := range slots {
		if s.css == "" {
			continue
		}
		sh := newSheet()
		sh.add(s.css, s.url, s.media)
		// What it @imports comes before it (one level of them).
		for _, imp := range sh.imports[:min(len(sh.imports), 8)] {
			if body, _, final, err := get(imp, "text/css,*/*;q=0.1", 4<<20); err == nil {
				in := newSheet()
				if final == nil {
					final, _ = url.Parse(imp)
				}
				in.add(string(body), final, s.media)
				f.sheets = append(f.sheets, in)
			}
		}
		f.sheets = append(f.sheets, sh)
	}
	return f
}

// decodeImage reads a picture: the ones Go knows, and SVG.
func decodeImage(body []byte, ct string) (image.Image, error) {
	head := bytes.TrimSpace(body[:min(len(body), 512)])
	if strings.Contains(ct, "svg") || bytes.HasPrefix(head, []byte("<svg")) ||
		(bytes.HasPrefix(head, []byte("<?xml")) && bytes.Contains(body[:min(len(body), 2048)], []byte("<svg"))) {
		if sv := parseSVG(body); sv != nil {
			return sv, nil
		}
		return nil, fmt.Errorf("can't read this SVG")
	}
	img, _, err := image.Decode(bytes.NewReader(body))
	return img, err
}

// fetchImage gets and decodes a picture on a page (nil if it can't).
func fetchImage(src string) image.Image {
	body, ct, _, err := get(src, "image/png,image/jpeg,image/gif,image/webp,image/svg+xml;q=0.9,*/*;q=0.1", 8<<20)
	if err != nil {
		return nil
	}
	img, err := decodeImage(body, ct)
	if err != nil {
		return nil
	}
	return img
}

// dataImage decodes a data: URL's picture.
func dataImage(src string) image.Image {
	comma := strings.IndexByte(src, ',')
	if comma < 0 {
		return nil
	}
	meta, payload := src[5:comma], src[comma+1:]
	var body []byte
	if strings.HasSuffix(meta, ";base64") {
		b, err := base64.StdEncoding.DecodeString(strings.TrimSpace(payload))
		if err != nil {
			b, err = base64.RawStdEncoding.DecodeString(strings.TrimRight(strings.TrimSpace(payload), "="))
			if err != nil {
				return nil
			}
		}
		body = b
	} else {
		p, err := url.PathUnescape(payload)
		if err != nil {
			p = payload
		}
		body = []byte(p)
	}
	img, err := decodeImage(body, meta)
	if err != nil {
		return nil
	}
	return img
}

// errorPage is the page shown when one couldn't be opened.
func errorPage(u *url.URL, err error) fetched {
	host := u.Host
	if host == "" {
		host = u.String()
	}
	doc, _ := html.Parse(strings.NewReader("<title>Can't open " + html.EscapeString(host) + "</title>" +
		"<h2>Couldn't open " + html.EscapeString(host) + "</h2><p>" + html.EscapeString(err.Error()) + "</p>" +
		"<p>Check the address, or that the network is up (try <code>ping 10.0.2.2</code> in Terminal).</p>"))
	return withSheets(fetched{url: u, doc: doc})
}

// ---- forms ----

type fieldKind int

const (
	fieldText fieldKind = iota
	fieldHidden
	fieldSubmit
	fieldSelect
)

type field struct {
	form        *form
	kind        fieldKind
	name, value string
	placeholder string
	password    bool
}

type form struct {
	action *url.URL
	method string
	fields []*field
}

// values is what the form sends, with the button that sent it (if it has a name).
func (f *form) values(by *field) url.Values {
	v := url.Values{}
	for _, fl := range f.fields {
		if fl.name == "" || (fl.kind == fieldSubmit && fl != by) {
			continue
		}
		v.Add(fl.name, fl.value)
	}
	return v
}

// ---- what's laid out ----

type runKind int

const (
	runText runKind = iota
	runImage
	runField
	runBox   // a background and borders
	runCheck // a checkbox or radio button
	runHit   // where a button is: clicking it there presses it
)

type run struct {
	kind runKind
	x, y int // top-left; y is the line's top
	w, h int
	base int // baseline, from the top of the page
	text string
	st   style
	img  image.Image // runImage: nil while it loads
	fld  *field      // runField, runHit
	box  *boxPaint   // runBox
	// joined: its leading space is part of the same link (so the underline covers it).
	joined  bool
	checked bool
	round   bool
}

type page struct {
	url    *url.URL
	title  string
	runs   []run
	height int
	bg     uint32
	images []string // pictures still to fetch
	forms  []*form
}

const (
	textColor = 0x1d2129
	linkColor = 0x1a62c9
	dimColor  = 0x6b7280
)

type fontKey struct {
	size float64
	mono bool
}

var fonts = map[fontKey]*ui.Font{}

func fontFor(st style) *ui.Font {
	k := fontKey{float64(int(st.size*2+0.5)) / 2, st.mono}
	if k.size < 4 {
		k.size = 4
	}
	if f, ok := fonts[k]; ok {
		return f
	}
	var f *ui.Font
	if k.mono {
		f = ui.LoadMono(k.size)
	} else {
		f = ui.LoadFont(k.size)
	}
	fonts[k] = f
	return f
}

// Pictures: as fetched (nil when it couldn't be), and scaled copies.
type imageCache struct {
	got    map[string]image.Image
	scaled map[string]image.Image
}

func newImageCache() *imageCache {
	return &imageCache{got: map[string]image.Image{}, scaled: map[string]image.Image{}}
}

// data is a data: URL's picture (decoded once).
func (c *imageCache) data(src string) image.Image {
	if img, ok := c.got[src]; ok {
		return img
	}
	img := dataImage(src)
	c.got[src] = img
	return img
}

func (c *imageCache) sized(src string, img image.Image, w, h int) image.Image {
	return c.sizedFit(src, img, w, h, "")
}

// sizedFit is img at w x h; object-fit cover crops it to fill that, contain fits it inside.
func (c *imageCache) sizedFit(src string, img image.Image, w, h int, fit string) image.Image {
	if w <= 0 || h <= 0 || w > 8000 || h > 8000 {
		return img
	}
	b := img.Bounds()
	if fit != "cover" && fit != "contain" && b.Dx() == w && b.Dy() == h {
		return img
	}
	key := src + "@" + strconv.Itoa(w) + "x" + strconv.Itoa(h) + fit
	if s, ok := c.scaled[key]; ok {
		return s
	}
	var dst image.Image
	if sv, ok := img.(*svgImage); ok && fit == "" {
		dst = sv.render(w, h)
	} else {
		out := image.NewRGBA(image.Rect(0, 0, w, h))
		srcR := b
		dstR := out.Bounds()
		switch fit {
		case "cover":
			// The middle part of the picture, at the box's shape.
			if b.Dx()*h > b.Dy()*w {
				cw := b.Dy() * w / max(1, h)
				srcR = image.Rect(b.Min.X+(b.Dx()-cw)/2, b.Min.Y, b.Min.X+(b.Dx()+cw)/2, b.Max.Y)
			} else {
				ch := b.Dx() * h / max(1, w)
				srcR = image.Rect(b.Min.X, b.Min.Y+(b.Dy()-ch)/2, b.Max.X, b.Min.Y+(b.Dy()+ch)/2)
			}
		case "contain":
			if b.Dx()*h > b.Dy()*w {
				ch := b.Dy() * w / max(1, b.Dx())
				dstR = image.Rect(0, (h-ch)/2, w, (h+ch)/2)
			} else {
				cw := b.Dx() * h / max(1, b.Dy())
				dstR = image.Rect((w-cw)/2, 0, (w+cw)/2, h)
			}
		}
		if sv, ok := img.(*svgImage); ok {
			img = sv.render(b.Dx(), b.Dy())
		}
		xdraw.ApproxBiLinear.Scale(out, dstR, img, srcR, xdraw.Over, nil)
		dst = out
	}
	c.scaled[key] = dst
	return dst
}

// layoutPage lays a fetched page out for a window width x height.
func layoutPage(f fetched, width, height int, images *imageCache) *page {
	e := &engine{sheets: f.sheets, vw: width, vh: height, base: f.url, styles: map[*html.Node]*cstyle{},
		images: images, wanted: map[string]bool{}, cache: map[measureKey]int{}}
	e.env = cssEnv{vw: float64(width), vh: float64(height), root: 16}
	p := &page{url: f.url, bg: 0xffffff}
	switch {
	case f.img != nil:
		b := f.img.Bounds()
		w, h := b.Dx(), b.Dy()
		if w > width-32 {
			h = h * (width - 32) / max(1, w)
			w = width - 32
		}
		e.runs = append(e.runs, run{kind: runImage, x: max(16, (width-w)/2), y: 16, w: w, h: h, img: images.sized(f.url.String(), f.img, w, h)})
		p.height = h + 32
		p.bg = 0x22252b
	case f.doc != nil:
		root := rootStyle(width)
		e.computeAll(f.doc, root)
		var htmlNode *html.Node
		for c := f.doc.FirstChild; c != nil; c = c.NextSibling {
			if c.Type == html.ElementNode {
				htmlNode = c
				break
			}
		}
		if htmlNode == nil {
			break
		}
		hs := e.styles[htmlNode]
		// The page's background: the root's, or else the body's.
		if hs.bgA > 0 {
			p.bg = blendWhite(hs.bg, hs.bgA)
		} else {
			for c := htmlNode.FirstChild; c != nil; c = c.NextSibling {
				if c.Data == "body" {
					if bs := e.styles[c]; bs != nil && bs.bgA > 0 {
						p.bg = blendWhite(bs.bg, bs.bgA)
					}
				}
			}
		}
		p.height = e.layoutBlock(htmlNode, hs, 0, 0, width, ictx{}, 0)
		for _, r := range e.runs {
			p.height = max(p.height, r.y+r.h)
		}
	default:
		st := rootStyle(width)
		st.white = "pre-wrap"
		st.mono = true
		st.fontSize = 14
		ic := e.newInline(st, 16, 16, width-32)
		ic.text(f.text, st, ictx{})
		ic.finishLine()
		p.height = ic.y + 16
	}
	p.title = strings.TrimSpace(e.title)
	p.runs = e.runs
	p.images = e.want
	p.forms = e.forms
	return p
}

func blendWhite(rgb uint32, a uint8) uint32 {
	mix := func(c uint32) uint32 { return (c*uint32(a) + 255*(255-uint32(a))) / 255 }
	return mix(rgb>>16&0xff)<<16 | mix(rgb>>8&0xff)<<8 | mix(rgb&0xff)
}

func attr(n *html.Node, key string) string {
	for _, a := range n.Attr {
		if a.Key == key {
			return a.Val
		}
	}
	return ""
}

// textOf is the text inside a node (a button's label).
func textOf(n *html.Node) string {
	var b strings.Builder
	var walk func(*html.Node)
	walk = func(n *html.Node) {
		if n.Type == html.TextNode {
			b.WriteString(n.Data)
		}
		for c := n.FirstChild; c != nil; c = c.NextSibling {
			walk(c)
		}
	}
	walk(n)
	return strings.Join(strings.Fields(b.String()), " ")
}

// The page Polaris opens with.
const startPage = `<html><head><title>Polaris</title></head><body>
<center>
<h1>Polaris</h1>
<form action="https://lite.duckduckgo.com/lite/" method="get">
<input type="text" name="q" size="40" placeholder="Search the web"> <input type="submit" value="Search">
</form>
</center>
<p>KernelProject2's browser, named after the North Star. Type an address or a search in the bar
above, or here, and click links to follow them. Back is the Backspace key or the arrow button;
the wheel, the arrow keys and Page Up/Down scroll; Tab goes from box to box on a page.</p>
<h3>Sites that read well here</h3>
<ul>
<li><a href="https://en.m.wikipedia.org/wiki/Special:Random">Wikipedia</a>: a random article</li>
<li><a href="https://text.npr.org/">NPR</a>: the news, as text</li>
<li><a href="https://lite.cnn.com/">CNN Lite</a></li>
<li><a href="https://news.ycombinator.com/">Hacker News</a></li>
<li><a href="https://www.gnu.org/">GNU</a></li>
<li><a href="https://example.com/">example.com</a></li>
</ul>
<p><small>It shows HTML with its style sheets (CSS: boxes, colors, flex and grid layouts), pictures
(PNG, JPEG, GIF, WebP and SVG) and forms. It doesn't run JavaScript, so pages built by scripts show
only what's in their HTML.</small></p>
</body></html>`
