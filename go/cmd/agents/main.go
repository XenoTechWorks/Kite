// agents: installs AI coding agents that run in the terminal, as their makers ship them for
// Linux, onto the disk (the store Software and pkg use: /root/.local/software/NAME, linked into
// place again at every boot).
//
//	agents list               what there is, and what's installed
//	agents install NAME       download and install it (codex, opencode)
//	agents remove NAME        take it away
//
// They're big (over 100 MiB each), so they aren't on the boot image. Each needs its maker's API
// key: Codex OPENAI_API_KEY; opencode one of its providers' (ANTHROPIC_API_KEY, OPENAI_API_KEY...).
package main

import (
	"archive/tar"
	"compress/gzip"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

const store = "/root/.local/software"

type agent struct {
	name, about, version, url string
	// What its maker calls the program inside the archive (the biggest file is used otherwise).
	inside string
	key    string
}

// Pinned releases (each at least two weeks old when picked).
var catalog = []agent{
	{
		name: "codex", about: "OpenAI's Codex CLI: a coding agent in the terminal", version: "0.167.0",
		url:    "https://github.com/openai/codex/releases/download/rust-v0.167.0/codex-x86_64-unknown-linux-musl.tar.gz",
		inside: "codex-x86_64-unknown-linux-musl", key: "OPENAI_API_KEY",
	},
	{
		name: "opencode", about: "opencode: an open source coding agent for the terminal", version: "2.2.6",
		url:    "https://github.com/sst/opencode/releases/download/v2.2.6/opencode-linux-x64-baseline.tar.gz",
		inside: "opencode", key: "ANTHROPIC_API_KEY (or another provider's)",
	},
}

func find(name string) *agent {
	for i := range catalog {
		if catalog[i].name == name {
			return &catalog[i]
		}
	}
	return nil
}

func installed(name string) bool {
	_, err := os.Stat(filepath.Join(store, name, ".package", "info"))
	return err == nil
}

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: agents list | install NAME | remove NAME")
		os.Exit(2)
	}
	switch os.Args[1] {
	case "list":
		for _, a := range catalog {
			mark := ""
			if installed(a.name) {
				mark = " [installed]"
			}
			fmt.Printf("%-10s %-8s %s%s\n", a.name, a.version, a.about, mark)
		}
	case "install":
		if len(os.Args) < 3 {
			fmt.Fprintln(os.Stderr, "usage: agents install NAME")
			os.Exit(2)
		}
		for _, name := range os.Args[2:] {
			a := find(name)
			if a == nil {
				fmt.Fprintf(os.Stderr, "agents: no %s here (agents list says what there is)\n", name)
				os.Exit(1)
			}
			if err := install(a); err != nil {
				fmt.Fprintf(os.Stderr, "agents: %s: %v\n", name, err)
				os.Exit(1)
			}
		}
	case "remove":
		if len(os.Args) < 3 || find(os.Args[2]) == nil || !installed(os.Args[2]) {
			fmt.Fprintln(os.Stderr, "agents: that isn't installed")
			os.Exit(1)
		}
		name := os.Args[2]
		link := filepath.Join("/usr/bin", name)
		if t, err := os.Readlink(link); err == nil && strings.HasPrefix(t, store+"/") {
			os.Remove(link)
		}
		if err := os.RemoveAll(filepath.Join(store, name)); err != nil {
			fmt.Fprintln(os.Stderr, "agents:", err)
			os.Exit(1)
		}
		fmt.Printf("Removed %s.\n", name)
	default:
		fmt.Fprintln(os.Stderr, "usage: agents list | install NAME | remove NAME")
		os.Exit(2)
	}
}

// progress reports a download as it goes.
type progress struct {
	r     io.Reader
	got   int64
	total int64
	last  time.Time
}

func (p *progress) Read(b []byte) (int, error) {
	n, err := p.r.Read(b)
	p.got += int64(n)
	if time.Since(p.last) > 300*time.Millisecond || err == io.EOF {
		p.last = time.Now()
		if p.total > 0 {
			fmt.Printf("\r  %3d%%  %d / %d MiB", p.got*100/p.total, p.got>>20, p.total>>20)
		} else {
			fmt.Printf("\r  %d MiB", p.got>>20)
		}
	}
	return n, err
}

func install(a *agent) error {
	dir := filepath.Join(store, a.name)
	bin := filepath.Join(dir, "usr", "bin", a.name)
	if err := os.MkdirAll(filepath.Dir(bin), 0o755); err != nil {
		return err
	}
	fmt.Printf("Downloading %s %s\n", a.name, a.version)
	resp, err := (&http.Client{Timeout: 30 * time.Minute}).Get(a.url)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return fmt.Errorf("the download said %s", resp.Status)
	}
	// Unpacked as it arrives, straight to the disk: the program, out of the archive.
	gz, err := gzip.NewReader(&progress{r: resp.Body, total: resp.ContentLength})
	if err != nil {
		return err
	}
	tr := tar.NewReader(gz)
	found := false
	for {
		h, err := tr.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			return err
		}
		if h.Typeflag != tar.TypeReg || filepath.Base(h.Name) != a.inside {
			continue
		}
		f, err := os.OpenFile(bin+".part", os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o755)
		if err != nil {
			return err
		}
		if _, err := io.Copy(f, tr); err != nil {
			f.Close()
			return err
		}
		if err := f.Close(); err != nil {
			return err
		}
		found = true
	}
	fmt.Println()
	if !found {
		return errors.New("its program wasn't in the download")
	}
	if err := os.Rename(bin+".part", bin); err != nil {
		return err
	}
	// Software's records: what it is, and what it puts on the system.
	pkgdir := filepath.Join(dir, ".package")
	os.MkdirAll(pkgdir, 0o755)
	info := fmt.Sprintf("Package: %s\nVersion: %s\nAbout: %s\nCategory: Agents\n", a.name, a.version, a.about)
	if err := os.WriteFile(filepath.Join(pkgdir, "info"), []byte(info), 0o644); err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(pkgdir, "links"), []byte("usr/bin/"+a.name+"\n"), 0o644); err != nil {
		return err
	}
	// In place now (init links it again at every boot).
	link := filepath.Join("/usr/bin", a.name)
	if _, err := os.Lstat(link); err != nil {
		os.Symlink(bin, link)
	}
	st, _ := os.Stat(bin)
	size := int64(0)
	if st != nil {
		size = st.Size()
	}
	fmt.Printf("Installed %s (%d MiB). Run it as `%s`; it needs %s.\n", a.name, size>>20, a.name, a.key)
	return nil
}

// (kept sorted for `agents list`)
func init() { sort.Slice(catalog, func(i, j int) bool { return catalog[i].name < catalog[j].name }) }
