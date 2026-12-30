#!/usr/bin/env python3
"""Regenerate manual/rk3588-hvisor-manual.html from the Markdown source.

Renders the Markdown with markdown-it-py (CommonMark/GFM), assigns stable
heading ids, appends the "#" headerlink, builds the sidebar TOC (h2+h3),
and inlines the SVG figures as <figure class="svg-figure">.  The page
template (head/CSS and sidebar/article wrappers) is taken from the existing
HTML file.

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
MD = ROOT / "manual" / "rk3588-hvisor-manual.md"
HTML = ROOT / "manual" / "rk3588-hvisor-manual.html"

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

# Build sidebar TOC (h2 with nested h3, no empty sublists).
sections = []
for level, hid, text in toc_items:
    if level == 2:
        sections.append([hid, text, []])
    elif sections:
        sections[-1][2].append((hid, text))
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
toc_html = "\n".join(toc)

old = HTML.read_text(encoding="utf-8")
pre_toc = old[: old.index('<nav class="toc">')]
after_nav = old[old.index("</nav>") + len("</nav>"):]
a_open = after_nav.index("<article>") + len("<article>")
a_close = after_nav.index("</article>")
pre_article = after_nav[:a_open]
post_article = after_nav[a_close:]

new = (pre_toc + '<nav class="toc">' + toc_html + "</nav>" +
       pre_article + content + post_article)
HTML.write_text(new, encoding="utf-8")
print(f"wrote {HTML} ({len(new)} bytes), inlined {n_svg} svg figures")
