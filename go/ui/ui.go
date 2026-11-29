// Package ui draws into a Wayland surface's pixels: rectangles, circles, text (TrueType, through
// golang.org/x/image) and the icon theme's PNGs.
package ui

import (
	"image"
	"image/color"
	"image/draw"
	"image/png"
	"os"
	"strconv"

	"golang.org/x/image/font"
	"golang.org/x/image/font/opentype"
	"golang.org/x/image/math/fixed"
)

// Canvas is a surface's pixels: 0xAARRGGBB, alpha premultiplied, row after row. It's an
// image.Image you can draw on (draw.Image).
type Canvas struct {
	Pix  []uint32
	W, H int
}

func (c Canvas) ColorModel() color.Model { return color.RGBAModel }
func (c Canvas) Bounds() image.Rectangle { return image.Rect(0, 0, c.W, c.H) }

func (c Canvas) At(x, y int) color.Color {
	if x < 0 || y < 0 || x >= c.W || y >= c.H {
		return color.RGBA{}
	}
	p := c.Pix[y*c.W+x]
	return color.RGBA{uint8(p >> 16), uint8(p >> 8), uint8(p), uint8(p >> 24)}
}

func (c Canvas) Set(x, y int, col color.Color) {
	if x < 0 || y < 0 || x >= c.W || y >= c.H {
		return
	}
	r, g, b, a := col.RGBA()
	c.Pix[y*c.W+x] = (a>>8)<<24 | (r>>8)<<16 | (g>>8)<<8 | b>>8
}

// Fill paints a rectangle with an opaque color (0xRRGGBB).
func (c Canvas) Fill(r image.Rectangle, rgb uint32) {
	r = r.Intersect(c.Bounds())
	for y := r.Min.Y; y < r.Max.Y; y++ {
		row := c.Pix[y*c.W:]
		for x := r.Min.X; x < r.Max.X; x++ {
			row[x] = 0xff000000 | rgb
		}
	}
}

// Blend paints a rectangle with a color at alpha (0..255) over what's there.
func (c Canvas) Blend(r image.Rectangle, rgb uint32, alpha uint32) {
	r = r.Intersect(c.Bounds())
	for y := r.Min.Y; y < r.Max.Y; y++ {
		row := c.Pix[y*c.W:]
		for x := r.Min.X; x < r.Max.X; x++ {
			row[x] = mix(row[x], rgb, alpha)
		}
	}
}

// RoundRect paints a rectangle with rounded corners (soft edged).
func (c Canvas) RoundRect(r image.Rectangle, radius int, rgb uint32, alpha uint32) {
	rr := float64(radius)
	for y := max(r.Min.Y, 0); y < min(r.Max.Y, c.H); y++ {
		for x := max(r.Min.X, 0); x < min(r.Max.X, c.W); x++ {
			// Distance outside the rounded corner, if in one.
			dx, dy := 0.0, 0.0
			fx, fy := float64(x)+0.5, float64(y)+0.5
			if fx < float64(r.Min.X)+rr {
				dx = float64(r.Min.X) + rr - fx
			} else if fx > float64(r.Max.X)-rr {
				dx = fx - (float64(r.Max.X) - rr)
			}
			if fy < float64(r.Min.Y)+rr {
				dy = float64(r.Min.Y) + rr - fy
			} else if fy > float64(r.Max.Y)-rr {
				dy = fy - (float64(r.Max.Y) - rr)
			}
			a := alpha
			if dx > 0 && dy > 0 {
				d := sqrt(dx*dx+dy*dy) - rr
				if d >= 0.5 {
					continue
				}
				if d > -0.5 {
					a = uint32(float64(alpha) * (0.5 - d))
				}
			}
			c.Pix[y*c.W+x] = mix(c.Pix[y*c.W+x], rgb, a)
		}
	}
}

// Circle paints a disc (soft edged).
func (c Canvas) Circle(cx, cy, radius float64, rgb uint32) {
	for y := max(int(cy-radius-1), 0); y <= min(int(cy+radius+1), c.H-1); y++ {
		for x := max(int(cx-radius-1), 0); x <= min(int(cx+radius+1), c.W-1); x++ {
			dx, dy := float64(x)+0.5-cx, float64(y)+0.5-cy
			d := sqrt(dx*dx+dy*dy) - radius
			if d >= 0.5 {
				continue
			}
			a := uint32(255)
			if d > -0.5 {
				a = uint32(255 * (0.5 - d))
			}
			c.Pix[y*c.W+x] = mix(c.Pix[y*c.W+x], rgb, a)
		}
	}
}

func mix(dst, rgb, alpha uint32) uint32 {
	inv := 255 - alpha
	r := ((rgb>>16)&0xff*alpha + (dst>>16)&0xff*inv) / 255
	g := ((rgb>>8)&0xff*alpha + (dst>>8)&0xff*inv) / 255
	b := (rgb&0xff*alpha + dst&0xff*inv) / 255
	return 0xff000000 | r<<16 | g<<8 | b
}

func sqrt(x float64) float64 {
	if x <= 0 {
		return 0
	}
	z := x
	for i := 0; i < 20; i++ {
		z = (z + x/z) / 2
	}
	return z
}

// Font is a TrueType font at one size.
type Font struct{ face font.Face }

// FontPaths are where LoadFont looks: $UI_FONT, then KernelProject2's font, then common ones.
var FontPaths = []string{
	os.Getenv("UI_FONT"),
	"/usr/share/fonts/Inter.ttf",
	"/usr/share/fonts/TTF/DejaVuSans.ttf",
	"/usr/share/fonts/dejavu/DejaVuSans.ttf",
	"/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
	"/usr/share/fonts/noto/NotoSans-Regular.ttf",
}

// MonoPaths are where LoadMono looks for a monospaced font.
var MonoPaths = []string{
	os.Getenv("UI_MONO_FONT"),
	"/usr/share/fonts/JetBrainsMono.ttf",
	"/usr/share/fonts/TTF/DejaVuSansMono.ttf",
	"/usr/share/fonts/dejavu/DejaVuSansMono.ttf",
	"/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
}

// LoadFont loads the first font it finds, at size pixels. Nil if none loads.
func LoadFont(size float64) *Font { return LoadFontFrom(FontPaths, size) }

// LoadMono loads a monospaced font (or, failing that, the normal one).
func LoadMono(size float64) *Font {
	if f := LoadFontFrom(MonoPaths, size); f != nil {
		return f
	}
	return LoadFont(size)
}

// LoadFontFrom loads the first of paths that loads, at size pixels.
func LoadFontFrom(paths []string, size float64) *Font {
	for _, path := range paths {
		if path == "" {
			continue
		}
		data, err := os.ReadFile(path)
		if err != nil {
			continue
		}
		f, err := opentype.Parse(data)
		if err != nil {
			continue
		}
		face, err := opentype.NewFace(f, &opentype.FaceOptions{Size: size, DPI: 72, Hinting: font.HintingFull})
		if err != nil {
			continue
		}
		return &Font{face: face}
	}
	return nil
}

// Text draws s with its baseline at y, starting at x. It returns the width.
func (f *Font) Text(c draw.Image, x, y int, s string, rgb uint32) int {
	if f == nil {
		return 0
	}
	d := font.Drawer{
		Dst:  c,
		Src:  image.NewUniform(color.RGBA{uint8(rgb >> 16), uint8(rgb >> 8), uint8(rgb), 0xff}),
		Face: f.face,
		Dot:  fixed.P(x, y),
	}
	d.DrawString(s)
	return (d.Dot.X - fixed.I(x)).Round()
}

// TextAlpha draws s like Text, at alpha (0..255) over what's there.
func (f *Font) TextAlpha(c draw.Image, x, y int, s string, rgb uint32, alpha uint8) int {
	if f == nil {
		return 0
	}
	if alpha == 255 {
		return f.Text(c, x, y, s, rgb)
	}
	d := font.Drawer{
		Dst:  c,
		Src:  image.NewUniform(color.NRGBA{uint8(rgb >> 16), uint8(rgb >> 8), uint8(rgb), alpha}),
		Face: f.face,
		Dot:  fixed.P(x, y),
	}
	d.DrawString(s)
	return (d.Dot.X - fixed.I(x)).Round()
}

// Descent is how far letters like g and p reach below the baseline.
func (f *Font) Descent() int {
	if f == nil {
		return 0
	}
	return f.face.Metrics().Descent.Round()
}

// Width is how wide s is.
func (f *Font) Width(s string) int {
	if f == nil {
		return 0
	}
	return font.MeasureString(f.face, s).Round()
}

// Fit shortens s with "…" until it's at most width wide.
func (f *Font) Fit(s string, width int) string {
	if f.Width(s) <= width {
		return s
	}
	r := []rune(s)
	for len(r) > 0 {
		r = r[:len(r)-1]
		if t := string(r) + "…"; f.Width(t) <= width {
			return t
		}
	}
	return ""
}

// Ascent is how far the font's tall letters reach above the baseline.
func (f *Font) Ascent() int {
	if f == nil {
		return 0
	}
	return f.face.Metrics().Ascent.Round()
}

var icons = map[string]image.Image{}

// Icon is the icon theme's picture for name at size (16, 22, 32, 48 or 64), or nil: Papirus,
// then Oxygen, from /usr/share/icons (or $UI_ICONS).
func Icon(name string, size int) image.Image {
	key := name + "@" + strconv.Itoa(size)
	if img, ok := icons[key]; ok {
		return img
	}
	var img image.Image
	base := os.Getenv("UI_ICONS")
	if base == "" {
		base = "/usr/share/icons"
	}
	for _, theme := range []string{"papirus", "oxygen"} {
		f, err := os.Open(base + "/" + theme + "/" + strconv.Itoa(size) + "x" + strconv.Itoa(size) + "/" + name + ".png")
		if err != nil {
			continue
		}
		img, err = png.Decode(f)
		f.Close()
		if err == nil {
			break
		}
	}
	icons[key] = img
	return img
}

// DrawIcon draws an icon with its top-left corner at (x, y).
func DrawIcon(c Canvas, img image.Image, x, y int) {
	if img == nil {
		return
	}
	b := img.Bounds()
	draw.Draw(c, image.Rect(x, y, x+b.Dx(), y+b.Dy()), img, b.Min, draw.Over)
}
