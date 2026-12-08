#!/usr/bin/env python3
import html, os, subprocess, sys
from pathlib import Path
from markdown_it import MarkdownIt
from mdit_py_plugins.dollarmath import dollarmath_plugin
from mdit_py_plugins.amsmath import amsmath_plugin

KATEX = "https://cdn.jsdelivr.net/npm/katex@0.16.22/dist"

def render(md_text: str, title: str) -> str:
    md = (MarkdownIt("commonmark", {"html": True}).enable("table")
          .use(dollarmath_plugin, allow_space=True, double_inline=True)
          .use(amsmath_plugin))
    body = md.render(md_text)
    return f"""<!doctype html><html><head><meta charset="utf-8"><title>{html.escape(title)}</title>
<link rel="stylesheet" href="{KATEX}/katex.min.css">
<script defer src="{KATEX}/katex.min.js"></script>
<style>
:root {{ color-scheme: dark; }}
body {{ background:#11141a; color:#d6d9df; font: 17px/1.6 Charter, "Iowan Old Style", Georgia, serif;
       max-width: 46em; margin: 2.5em auto; padding: 0 1.5em; }}
h1,h2,h3 {{ color:#9cbcf0; line-height:1.25; font-weight:600; }}
h1 {{ font-size:1.8em; }} h2 {{ font-size:1.4em; }} h3 {{ font-size:1.15em; }}
a {{ color:#8ab4f8; }}
code {{ font: 0.88em "SF Mono", Menlo, monospace; background:#1c2029; padding:0.1em 0.3em; border-radius:4px; }}
pre {{ background:#1c2029; padding:0.9em 1em; border-radius:6px; overflow-x:auto; }}
pre code {{ background:none; padding:0; }}
table {{ border-collapse:collapse; }} th,td {{ border:1px solid #333a46; padding:0.3em 0.7em; }}
blockquote {{ border-left:3px solid #333a46; margin-left:0; padding-left:1em; color:#aab0ba; }}
.katex {{ font-size:1.1em; }}
.katex-display {{ margin:1.1em 0; overflow-x:auto; overflow-y:hidden; }}
</style></head><body>
{body}
<script>
document.addEventListener("DOMContentLoaded", () => {{
  for (const el of document.querySelectorAll(".math")) {{
    const display = el.classList.contains("block") || el.tagName === "DIV" || el.classList.contains("amsmath");
    try {{ katex.render(el.textContent, el, {{displayMode: display, throwOnError: false}}); }}
    catch (e) {{ el.style.color = "#f28b82"; }}
  }}
}});
</script></body></html>"""

def main() -> None:
    if len(sys.argv) < 2:
        sys.exit("usage: mdmath FILE.md [--no-open]")
    src = Path(sys.argv[1]).expanduser().resolve()
    out = src.with_suffix(".html")
    out.write_text(render(src.read_text(), src.stem))
    print(out)
    if "--no-open" in sys.argv:
        return
    url = f"file://{out}"
    if os.environ.get("REX_BLOCK"):
        subprocess.run(["rex", "split", "-b", os.environ["REX_BLOCK"], "--split=right", "--focus=false",
                        "--", "leaf", "browser", "--overlay", url], check=True, stdout=subprocess.DEVNULL)
    else:
        subprocess.run(["open", url], check=True)

if __name__ == "__main__":
    main()
