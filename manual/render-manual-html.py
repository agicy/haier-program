#!/usr/bin/env python3
"""Regenerate the manual HTML documents from manual/rk3588-hvisor-manual.md.

Outputs:
  manual/rk3588-hvisor-manual.html   single-file edition (CSS/JS/SVG inlined)
  manual/html/index.html             multi-page edition: cover + chapter TOC
  manual/html/chNN.html              one page per numbered chapter (ch01..ch17)
  manual/html/assets/style.css       base CSS shared by both editions
  manual/html/assets/multipage.css   multi-page only styles
  manual/html/assets/app.js          copy-button script

The Markdown source is the single source of truth; both editions render the
same blocks (same heading ids and HTML), the multi-page edition just cuts the
rendered content at the top-level <h2> chapter boundaries.

Usage:
    python3 -m pip install markdown-it-py
    python3 manual/render-manual-html.py
"""
import re
import sys
from pathlib import Path

from markdown_it import MarkdownIt
from markdown_it.token import Token

ROOT = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent
MANUAL = ROOT / "manual"
MD = MANUAL / "rk3588-hvisor-manual.md"
HTML = MANUAL / "rk3588-hvisor-manual.html"
SITE = MANUAL / "html"
ASSETS = SITE / "assets"

TITLE = "RK3588 hvisor 多 zone 部署手册"
TOPBAR = "RK3588 / hvisor / zone0 / zone1 / Android / AMP"
SIDEBAR_NOTE = "本手册按当前系统整理：zone0 Linux、zone1 AI Linux、zone2 Android 14、RT-Thread AMP。"
SIDEBAR_NOTE_SITE = SIDEBAR_NOTE + ' · <a href="../rk3588-hvisor-manual.html">单文件版</a>'

CSS = (ASSETS / "style.css").read_text(encoding="utf-8")
APP_JS = (ASSETS / "app.js").read_text(encoding="utf-8")

src = MD.read_text(encoding="utf-8")

# Drop the in-document "## 目录" list: the HTML sidebar is the TOC.
lines = src.splitlines()
out_lines = []
i = 0
while i < len(lines):
    if lines[i].strip() == "## 目录":
        i += 1
        while i < len(lines) and not lines[i].startswith("## 1. "):
            i += 1
        continue
    out_lines.append(lines[i])
    i += 1
body_md = "\n".join(out_lines)

md = MarkdownIt("default", {"html": False})
tokens = md.parse(body_md)

used_ids = {}


def unique_id(text: str) -> str:
    s = text.encode("ascii", "ignore").decode("ascii").lower()
    s = re.sub(r"[^\w\s-]", "", s)
    s = re.sub(r"[\s]+", "-", s).strip("-")
    if not s:
        s = "section"
    if s in used_ids:
        used_ids[s] += 1
        s = f"{s}_{used_ids[s]}"
    else:
        used_ids[s] = 0
    return s


def inline_text(inline_tok) -> str:
    parts = []
    for ch in inline_tok.children or []:
        if ch.type in ("text", "code_inline"):
            parts.append(ch.content)
        elif ch.type == "softbreak":
            parts.append(" ")
    return "".join(parts)


# Assign heading ids, append headerlinks, collect TOC items.
toc_items = []
k = 0
while k < len(tokens):
    tok = tokens[k]
    if tok.type == "heading_open":
        inline_tok = tokens[k + 1]
        text = inline_text(inline_tok)
        hid = unique_id(text)
        tok.attrSet("id", hid)
        link = Token("html_inline", "", 0)
        link.content = (f'<a class="headerlink" href="#{hid}" '
                        'title="Permanent link">#</a>')
        inline_tok.children.append(link)
        level = int(tok.tag[1])
        if level in (2, 3):
            toc_items.append((level, hid, text))
    k += 1

content = md.renderer.render(tokens, md.options, {})


def svg_repl(m):
    rel, alt = m.group(1), m.group(2)
    svg = (MD.parent / rel).read_text(encoding="utf-8")
    if not svg.endswith("\n"):
        svg += "\n"
    return ('<figure class="svg-figure">' + svg +
            "<figcaption>" + alt + "</figcaption></figure>")


content, n_svg = re.subn(
    r'<p><img src="([^"]+\.svg)" alt="([^"]*)"\s*/?></p>', svg_repl, content
)

# Group TOC items into chapters: [(h2_id, h2_text, [(h3_id, h3_text), ...])].
sections = []
for level, hid, text in toc_items:
    if level == 2:
        sections.append((hid, text, []))
    elif sections:
        sections[-1][2].append((hid, text))


def toc_html_anchored() -> str:
    toc = ['<div class="toc">', "<ul>"]
    for hid, text, subs in sections:
        if subs:
            toc.append(f'<li><a href="#{hid}">{text}</a>')
            toc.append("<ul>")
            for shid, stext in subs:
                toc.append(f'<li><a href="#{shid}">{stext}</a></li>')
            toc.append("</ul>")
            toc.append("</li>")
        else:
            toc.append(f'<li><a href="#{hid}">{text}</a></li>')
    toc.append("</ul>")
    toc.append("</div>")
    return "\n".join(toc)


def single_html(toc_html: str, body_html: str) -> str:
    return (
        '<!doctype html>\n<html lang="zh-CN">\n<head>\n<meta charset="utf-8">\n'
        '<meta name="viewport" content="width=device-width, initial-scale=1">\n'
        f'<title>{TITLE}</title>\n<style>\n{CSS}</style>\n</head>\n<body>\n<div class="shell">\n'
        '  <aside class="sidebar">\n    <div class="brand">\n      <div class="logo">RK</div>\n'
        '      <div><strong>hvisor 多 zone</strong><span>RK3588 部署手册</span></div>\n    </div>\n'
        '    <div class="side-version">Android 14 · GKI</div>\n'
        f'    <nav class="toc">{toc_html}</nav>\n'
        f'    <div class="side-note">{SIDEBAR_NOTE}</div>\n  </aside>\n  <main class="content">\n'
        '    <div class="topbar">\n'
        f'      <span>{TOPBAR}</span>\n'
        '      <button class="print-btn" onclick="window.print()">打印 / 导出 PDF</button>\n    </div>\n'
        f'    <article>{body_html}</article>\n'
        f'    <div class="article-footer">{TITLE}</div>\n  </main>\n</div>\n'
        f'<script>\n{APP_JS.rstrip(chr(10))}\n</script>\n</body>\n</html>\n'
    )


HTML.write_text(single_html(toc_html_anchored(), content), encoding="utf-8")

# --- multi-page edition ------------------------------------------------------

# Cut the rendered content at the top-level <h2> chapter boundaries.
h2_matches = list(re.finditer(r'<h2 id="([^"]+)"', content))
if [m.group(1) for m in h2_matches] != [s[0] for s in sections]:
    raise SystemExit("h2 id sequence does not match the TOC sections")
if not h2_matches:
    raise SystemExit("no chapters found in the manual")

pages = [f"ch{i + 1:02d}.html" for i in range(len(sections))]
prefix = content[: h2_matches[0].start()]
chapters = []
for i, m in enumerate(h2_matches):
    end = h2_matches[i + 1].start() if i + 1 < len(h2_matches) else len(content)
    chapters.append(content[m.start():end])


def toc_html_pages(current: int | None, index_active: bool = False) -> str:
    cls = ' class="active"' if index_active else ""
    toc = ['<div class="toc">', "<ul>",
           f'<li><a{cls} href="index.html">封面与目录</a></li>']
    for i, (hid, text, subs) in enumerate(sections):
        page = pages[i]
        cls = ' class="active"' if current == i else ""
        if subs:
            toc.append(f'<li><a{cls} href="{page}">{text}</a>')
            toc.append("<ul>")
            for shid, stext in subs:
                toc.append(f'<li><a href="{page}#{shid}">{stext}</a></li>')
            toc.append("</ul>")
            toc.append("</li>")
        else:
            toc.append(f'<li><a{cls} href="{page}">{text}</a></li>')
    toc.append("</ul>")
    toc.append("</div>")
    return "\n".join(toc)


def index_toc_html() -> str:
    toc = ['<ul class="index-toc">']
    for i, (hid, text, subs) in enumerate(sections):
        page = pages[i]
        if subs:
            toc.append(f'<li><a href="{page}">{text}</a>')
            toc.append("<ul>")
            for shid, stext in subs:
                toc.append(f'<li><a href="{page}#{shid}">{stext}</a></li>')
            toc.append("</ul>")
            toc.append("</li>")
        else:
            toc.append(f'<li><a href="{page}">{text}</a></li>')
    toc.append("</ul>")
    return "\n".join(toc)


def page_html(title: str, topbar_span: str, sidebar_toc: str,
              article_html: str) -> str:
    return (
        '<!doctype html>\n<html lang="zh-CN">\n<head>\n<meta charset="utf-8">\n'
        '<meta name="viewport" content="width=device-width, initial-scale=1">\n'
        f'<title>{title}</title>\n'
        '<link rel="stylesheet" href="assets/style.css">\n'
        '<link rel="stylesheet" href="assets/multipage.css">\n'
        '</head>\n<body>\n<div class="shell">\n'
        '  <aside class="sidebar">\n    <div class="brand">\n      <div class="logo">RK</div>\n'
        '      <div><strong>hvisor 多 zone</strong><span>RK3588 部署手册</span></div>\n    </div>\n'
        '    <div class="side-version">Android 14 · GKI</div>\n'
        f'    <nav class="toc">{sidebar_toc}</nav>\n'
        f'    <div class="side-note">{SIDEBAR_NOTE_SITE}</div>\n  </aside>\n  <main class="content">\n'
        '    <div class="topbar">\n'
        f'      <span>{topbar_span}</span>\n'
        '      <button class="print-btn" onclick="window.print()">打印 / 导出 PDF</button>\n    </div>\n'
        f'    <article>{article_html}</article>\n'
        f'    <div class="article-footer">{TITLE}</div>\n  </main>\n</div>\n'
        '<script src="assets/app.js"></script>\n</body>\n</html>\n'
    )


def pager_html(i: int) -> str:
    prev_html = '<span class="prev"></span>'
    next_html = '<span class="next"></span>'
    if i > 0:
        prev_html = (f'<a class="prev" href="{pages[i - 1]}">'
                     f'&larr; {sections[i - 1][1]}</a>')
    if i + 1 < len(sections):
        next_html = (f'<a class="next" href="{pages[i + 1]}">'
                     f'{sections[i + 1][1]} &rarr;</a>')
    return ('\n<nav class="pager" aria-label="章节导航">'
            f'{prev_html}<a class="home" href="index.html">目录</a>'
            f'{next_html}</nav>\n')


SITE.mkdir(parents=True, exist_ok=True)
index_article = (
    prefix
    + '\n<h2 id="toc">目录</h2>\n'
    + index_toc_html()
    + '\n<p>本页为分章多页版；单文件版见 '
      '<a href="../rk3588-hvisor-manual.html">rk3588-hvisor-manual.html</a>'
      '（SVG 已内联，便于打印/转发）。</p>\n'
)
(SITE / "index.html").write_text(
    page_html(TITLE, TOPBAR, toc_html_pages(None, index_active=True),
              index_article),
    encoding="utf-8",
)

for i, (hid, text, _subs) in enumerate(sections):
    chapter_html = chapters[i] + pager_html(i)
    page = page_html(
        f"{text} — {TITLE}",
        f'<a href="index.html">{TITLE}</a> / {text}',
        toc_html_pages(i),
        chapter_html,
    )
    (SITE / pages[i]).write_text(page, encoding="utf-8")

print(f"wrote {HTML.relative_to(ROOT)} (single-file, {n_svg} svg figures)")
print(f"wrote {SITE.relative_to(ROOT)}/ {{index.html, {len(sections)} chapter pages, assets/}}")
