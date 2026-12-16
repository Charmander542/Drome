package main

import (
	"html/template"
	"strings"
)

// linkSharePage is everything the share page shows. Values are plain text;
// the template escapes them for each place they land.
type linkSharePage struct {
	Kind     shareKind
	Title    string
	Subtitle string
	Detail   string
	PageURL  string
	CoverURL string
	HasCover bool
	Deep     string
	Accent   string
}

type linkSharePageData struct {
	linkSharePage
	Headline    string
	Description string
	DeepURL     template.URL // drome:// links, checked before they get here
	AccentCSS   template.CSS
	OnAccentCSS template.CSS
}

var linkShareTemplate = template.Must(template.New("share").Parse(`<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<title>{{.Headline}}</title>
<link rel="canonical" href="{{.PageURL}}">
<meta name="description" content="{{.Description}}">
<meta property="og:type" content="{{.Kind.OGType}}">
<meta property="og:title" content="{{.Title}}">
<meta property="og:description" content="{{.Description}}">
<meta property="og:url" content="{{.PageURL}}">
<meta property="og:site_name" content="Boop">
<meta property="al:ios:url" content="{{.Deep}}">
<meta property="al:ios:app_name" content="Boop">
<meta name="apple-itunes-app" content="app-argument={{.Deep}}">
{{- if .HasCover}}
<meta property="og:image" content="{{.CoverURL}}">
<meta property="og:image:alt" content="{{.Headline}}">
<meta property="og:image:width" content="400">
<meta property="og:image:height" content="400">
<meta name="twitter:image" content="{{.CoverURL}}">
<link rel="preload" as="image" href="{{.CoverURL}}">
{{- end}}
<meta name="twitter:card" content="summary_large_image">
<meta name="twitter:title" content="{{.Title}}">
<meta name="twitter:description" content="{{.Description}}">
<meta name="theme-color" content="{{.Accent}}">
<script>
(function () {
  var ua = navigator.userAgent || "";
  if (/bot|crawler|spider|preview|facebookexternalhit|Twitterbot|Slackbot|Discordbot|WhatsApp|LinkedInBot|Applebot|Googlebot|Bingbot|SkypeUriPreview|Iframely|Embedly/i.test(ua)) return;
  window.location.replace({{.Deep}});
})();
</script>
<style>
  :root { color-scheme: dark; --accent: {{.AccentCSS}}; --on-accent: {{.OnAccentCSS}}; }
  * { box-sizing: border-box; }
  html, body { margin: 0; min-height: 100%; }
  body {
    min-height: 100dvh;
    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Display", "Segoe UI", sans-serif;
    color: #fff;
    background: #050507;
    overflow-x: hidden;
  }
  .scene {
    position: relative; min-height: 100dvh; isolation: isolate;
    display: flex; flex-direction: column; align-items: center; justify-content: center;
    padding: calc(20px + env(safe-area-inset-top)) 20px calc(24px + env(safe-area-inset-bottom));
  }
  .blur, .wash {
    position: fixed; inset: -48px;
    width: calc(100% + 96px); height: calc(100% + 96px);
    background-size: cover; background-position: center;
    pointer-events: none; z-index: 0;
    filter: blur(48px) saturate(1.35);
    transform: scale(1.08);
  }
  .wash { filter: none; background: var(--accent); opacity: .5; }
  .scrim { position: fixed; inset: 0; z-index: 1; pointer-events: none; background: rgba(0,0,0,.45); }
  .card {
    position: relative; z-index: 2;
    display: flex; flex-direction: column; align-items: stretch;
    width: min(380px, 100%);
    border-radius: 16px; overflow: hidden;
    background: rgba(12,12,16,.78);
    box-shadow: 0 18px 50px rgba(0,0,0,.45);
    color: inherit; text-decoration: none;
  }
  .frame { padding: 0; }
  .frame.round { padding: 28px 28px 0; }
  .art { display: block; width: 100%; aspect-ratio: 1; object-fit: cover; }
  .round .art { border-radius: 50%; }
  .art.fallback { background: color-mix(in srgb, var(--accent) 38%, #14141a); min-height: 220px; }
  .copy { display: flex; flex-direction: column; text-align: left; padding: 18px 18px 20px; }
  .round + .copy { text-align: center; }
  .kind {
    margin: 0 0 8px; font-size: 11px; font-weight: 700;
    letter-spacing: .14em; text-transform: uppercase;
    color: rgba(255,255,255,.48);
  }
  h1 { margin: 0; font-size: clamp(1.25rem, 4vw, 1.7rem); line-height: 1.15; letter-spacing: -.03em; font-weight: 750; }
  .subtitle { margin: 8px 0 0; font-size: 1.02rem; font-weight: 550; color: rgba(255,255,255,.86); }
  .detail { margin: 6px 0 0; font-size: .9rem; color: rgba(255,255,255,.5); }
  .actions { display: flex; flex-direction: column; align-items: stretch; gap: 10px; margin-top: 18px; }
  .play {
    display: flex; align-items: center; justify-content: center;
    width: 100%; padding: 14px 16px; border-radius: 10px;
    background: var(--accent); color: var(--on-accent);
    font-weight: 700; font-size: 1rem;
  }
  .hint { margin: 0; color: rgba(255,255,255,.38); font-size: .75rem; text-align: center; }
</style>
</head>
<body>
  <div class="scene">
    {{if .HasCover}}<div class="blur" id="bg"></div>{{else}}<div class="wash"></div>{{end}}
    <div class="scrim"></div>
    <a class="card" href="{{.DeepURL}}">
      <div class="frame{{if .Kind.Round}} round{{end}}">
        {{- if .HasCover}}
        <img class="art" src="{{.CoverURL}}" alt="{{.Title}}" width="400" height="400" fetchpriority="high" decoding="async" onload="document.getElementById('bg').style.backgroundImage='url('+JSON.stringify(this.currentSrc)+')'">
        {{- else}}
        <div class="art fallback" aria-hidden="true"></div>
        {{- end}}
      </div>
      <div class="copy">
        <p class="kind">{{.Kind.Label}}</p>
        <h1>{{.Title}}</h1>
        {{- if .Subtitle}}
        <p class="subtitle">{{.Subtitle}}</p>
        {{- end}}
        {{- if .Detail}}
        <p class="detail">{{.Detail}}</p>
        {{- end}}
        <div class="actions">
          <span class="play">{{.Kind.Action}}</span>
          <p class="hint">Opens the Boop app if it’s installed.</p>
        </div>
      </div>
    </a>
  </div>
</body>
</html>`))

func linkSharePageHTML(p linkSharePage) (string, error) {
	if p.Accent == "" || !hexColor.MatchString(p.Accent) {
		p.Accent = "#3D7EFF"
	}
	if p.Kind.Label == "" {
		p.Kind = shareKind{Label: "Boop", Action: "Open in Boop", OGType: "website"}
	}
	headline := p.Title
	if p.Subtitle != "" {
		headline += " — " + p.Subtitle
	}
	description := p.Subtitle
	if p.Detail != "" {
		if description != "" {
			description += " · "
		}
		description += p.Detail
	}
	if description == "" {
		description = p.Kind.Label + " on Boop"
	}
	deep := template.URL("#")
	if strings.HasPrefix(p.Deep, "drome://") {
		deep = template.URL(p.Deep)
	} else {
		p.Deep = ""
	}
	var out strings.Builder
	err := linkShareTemplate.Execute(&out, linkSharePageData{
		linkSharePage: p,
		Headline:      headline,
		Description:   description,
		DeepURL:       deep,
		AccentCSS:     template.CSS(p.Accent),
		OnAccentCSS:   template.CSS(contrastText(p.Accent)),
	})
	return out.String(), err
}
