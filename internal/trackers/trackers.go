// Package trackers names the open-tracking pixels an HTML mail carries.
//
// The stored HTML is left alone (ADR-0003): this is a projection, used to drop
// the images from Markdown and to tell a reader who is watching.
package trackers

import (
	"io"
	"strings"

	"golang.org/x/net/html"
)

// Identify returns the service that owns url, or empty when it is not a known
// tracker. Matching is a substring test against the lowercased URL, the same
// shape HEY and Simplify Gmail use.
func Identify(url string) string {
	if url == "" {
		return ""
	}
	lower := strings.ToLower(url)
	for _, s := range services {
		for _, p := range s.patterns {
			if strings.Contains(lower, p) {
				return s.name
			}
		}
	}
	return ""
}

// InHTML reports the named services whose pixels appear in doc, plus
// "tracker" when a 1×1 image is not on the list. Order is first-seen.
func InHTML(doc string) []string {
	if doc == "" {
		return nil
	}
	var out []string
	seen := map[string]bool{}
	add := func(name string) {
		if name == "" || seen[name] {
			return
		}
		seen[name] = true
		out = append(out, name)
	}

	z := html.NewTokenizer(strings.NewReader(doc))
	for {
		tt := z.Next()
		if tt == html.ErrorToken {
			if z.Err() == io.EOF {
				break
			}
			break
		}
		if tt != html.StartTagToken && tt != html.SelfClosingTagToken {
			continue
		}
		tn, hasAttr := z.TagName()
		if !hasAttr || !strings.EqualFold(string(tn), "img") {
			continue
		}
		var src, width, height, style string
		for {
			k, v, more := z.TagAttr()
			switch strings.ToLower(string(k)) {
			case "src":
				if src == "" {
					src = strings.TrimSpace(string(v))
				}
			case "width":
				if width == "" {
					width = strings.TrimSpace(string(v))
				}
			case "height":
				if height == "" {
					height = strings.TrimSpace(string(v))
				}
			case "style":
				if style == "" {
					style = string(v)
				}
			}
			if !more {
				break
			}
		}
		if src == "" {
			continue
		}
		if name := Identify(src); name != "" {
			add(name)
			continue
		}
		if isPixelDims(width, height, style) {
			add("tracker")
		}
	}
	return out
}

func isTinyDim(v string) bool {
	s := strings.ToLower(strings.TrimSpace(v))
	s = strings.TrimSuffix(s, "!important")
	s = strings.TrimSpace(s)
	return s == "0" || s == "1" || s == "0px" || s == "1px"
}

func isPixelDims(width, height, style string) bool {
	wTiny, hTiny := isTinyDim(width), isTinyDim(height)
	if wTiny && hTiny {
		return true
	}
	if style == "" {
		return false
	}
	for _, decl := range strings.Split(style, ";") {
		prop, val, ok := strings.Cut(decl, ":")
		if !ok {
			continue
		}
		switch strings.ToLower(strings.TrimSpace(prop)) {
		case "width":
			wTiny = isTinyDim(val)
		case "height":
			hTiny = isTinyDim(val)
		}
	}
	return wTiny && hTiny
}
