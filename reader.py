#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""局域网阅读服务：只读展示 projects/*/chapters 下的作品正文，富文本排版。"""

import html
import io
import os
import re
import socket
import sys
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = os.path.dirname(os.path.abspath(__file__))
PROJECTS = os.path.join(ROOT, "projects")
PORT = int(os.environ.get("READER_PORT", "8899"))

sys.stdout = io.TextIOWrapper(sys.stdout.buffer, encoding="utf-8", errors="replace")
sys.stderr = io.TextIOWrapper(sys.stderr.buffer, encoding="utf-8", errors="replace")

CHAPTER_RE = re.compile(r"^第\s*0*(\d+)\s*章")


def read_text(path):
    with open(path, "rb") as f:
        raw = f.read()
    for enc in ("utf-8-sig", "utf-8", "gb18030"):
        try:
            return raw.decode(enc)
        except UnicodeDecodeError:
            continue
    return raw.decode("utf-8", "replace")


def book_title(book_dir):
    meta = os.path.join(book_dir, "book.json")
    if os.path.exists(meta):
        m = re.search(r'"title"\s*:\s*"([^"]*)"', read_text(meta))
        if m and m.group(1).strip():
            return m.group(1).strip()
    return os.path.basename(book_dir)


def list_books():
    out = []
    if not os.path.isdir(PROJECTS):
        return out
    for name in sorted(os.listdir(PROJECTS)):
        d = os.path.join(PROJECTS, name)
        if not os.path.isdir(d) or not os.path.isdir(os.path.join(d, "chapters")):
            continue
        chapters = collect_chapters(name)
        if chapters:
            out.append({
                "id": name,
                "title": book_title(d),
                "count": len(chapters),
                "chars": sum(c["chars"] for c in chapters),
            })
    return out


def collect_chapters(book_id):
    base = os.path.join(PROJECTS, book_id, "chapters")
    items = []
    if not os.path.isdir(base):
        return items
    for vol in sorted(os.listdir(base)):
        vdir = os.path.join(base, vol)
        if not os.path.isdir(vdir):
            continue
        for fn in sorted(os.listdir(vdir)):
            if not fn.lower().endswith(".md") or fn.startswith("_"):
                continue
            m = CHAPTER_RE.match(fn)
            num = int(m.group(1)) if m else 10 ** 6
            path = os.path.join(vdir, fn)
            text = read_text(path)
            title = fn[:-3]
            first = text.strip().splitlines()[0].strip() if text.strip() else ""
            if first.startswith("#"):
                title = first.lstrip("#").strip() or title
            items.append({
                "vol": vol,
                "file": fn,
                "num": num,
                "title": title,
                "chars": len(re.sub(r"\s", "", text)),
                "mtime": os.path.getmtime(path),
            })
    items.sort(key=lambda c: (c["vol"], c["num"], c["file"]))
    return items


def inline_md(s):
    s = html.escape(s)
    s = re.sub(r"`([^`]+)`", r"<code>\1</code>", s)
    s = re.sub(r"\*\*([^*]+)\*\*", r"<strong>\1</strong>", s)
    s = re.sub(r"(?<![\*\w])\*([^*\n]+)\*(?!\*)", r"<em>\1</em>", s)
    s = re.sub(r"~~([^~]+)~~", r"<del>\1</del>", s)
    return s


def md_to_html(text):
    out = []
    para = []

    def flush():
        if para:
            body = "<br>".join(inline_md(x) for x in para)
            out.append(f'<p class="para">{body}</p>')
            para.clear()

    for raw in text.splitlines():
        line = raw.rstrip()
        if not line.strip():
            flush()
            continue
        if re.match(r"^\s*(---|\*\*\*|___)\s*$", line):
            flush()
            out.append('<hr class="rule">')
            continue
        m = re.match(r"^(#{1,6})\s+(.*)$", line)
        if m:
            flush()
            lvl = min(len(m.group(1)), 3)
            out.append(f'<h{lvl} class="md-h">{inline_md(m.group(2))}</h{3 if lvl == 3 else lvl}>')
            continue
        if line.lstrip().startswith(">"):
            flush()
            out.append(f'<blockquote>{inline_md(line.lstrip()[1:].strip())}</blockquote>')
            continue
        if re.match(r"^\s*[-*+]\s+", line):
            flush()
            item = re.sub(r"^\s*[-*+]\s+", "", line)
            out.append('<p class="bullet">' + inline_md(item) + "</p>")
            continue
        para.append(line.strip())
    flush()
    return "\n".join(out)


CSS = """
:root{
  --bg:#f6f1e7; --panel:#fffdf8; --ink:#2b2620; --muted:#8b8175;
  --accent:#9c5b3c; --line:#e4dccd; --shadow:0 1px 2px rgba(60,45,30,.06),0 8px 24px rgba(60,45,30,.06);
  --fs:19px; --serif:"Songti SC","Source Han Serif SC","Noto Serif SC","STSong",Georgia,serif;
  --sans:"PingFang SC","Microsoft YaHei","Noto Sans SC",system-ui,sans-serif;
}
html[data-theme="dark"]{--bg:#15161a;--panel:#1c1e23;--ink:#cfd3da;--muted:#7d838e;--accent:#c08a63;--line:#2a2d34;--shadow:0 1px 2px rgba(0,0,0,.4);}
html[data-theme="plain"]{--bg:#fff;--panel:#fff;--ink:#1a1a1a;--muted:#8a8a8a;--accent:#2f6fb0;--line:#e6e6e6;--shadow:none;}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--ink);font-family:var(--sans);-webkit-font-smoothing:antialiased}
a{color:var(--accent);text-decoration:none}
.wrap{display:flex;min-height:100vh}
.side{width:288px;flex:0 0 288px;background:var(--panel);border-right:1px solid var(--line);position:sticky;top:0;height:100vh;overflow-y:auto;padding:20px 16px 40px}
.side h1{font-size:17px;margin:0 0 4px;font-family:var(--serif)}
.side .sub{font-size:12px;color:var(--muted);margin-bottom:18px}
.vol{font-size:11px;letter-spacing:.12em;color:var(--muted);margin:18px 0 8px;text-transform:uppercase}
.toc a{display:flex;gap:8px;align-items:baseline;padding:7px 9px;border-radius:8px;font-size:13.5px;color:var(--ink);line-height:1.5}
.toc a:hover{background:rgba(156,91,60,.09)}
.toc a.on{background:rgba(156,91,60,.14);color:var(--accent);font-weight:600}
.toc a .n{font-size:11px;color:var(--muted);min-width:24px;font-variant-numeric:tabular-nums}
.main{flex:1;min-width:0}
.bar{position:sticky;top:0;z-index:20;display:flex;align-items:center;gap:10px;padding:10px 22px;background:color-mix(in srgb,var(--bg) 88%,transparent);backdrop-filter:blur(10px);border-bottom:1px solid var(--line)}
.bar .grow{flex:1}
.btn{border:1px solid var(--line);background:var(--panel);color:var(--ink);font-size:12.5px;padding:6px 11px;border-radius:20px;cursor:pointer;font-family:var(--sans)}
.btn:hover{border-color:var(--accent);color:var(--accent)}
.progress{position:absolute;left:0;bottom:-1px;height:2px;background:var(--accent);width:0;transition:width .08s linear}
article{max-width:46rem;margin:0 auto;padding:44px 26px 90px}
h2.chap{font-family:var(--serif);font-size:clamp(24px,3.1vw,33px);line-height:1.35;margin:0 0 10px;font-weight:700;letter-spacing:.01em}
.meta{display:flex;gap:14px;flex-wrap:wrap;font-size:12.5px;color:var(--muted);margin-bottom:28px;padding-bottom:18px;border-bottom:1px solid var(--line)}
.body{font-family:var(--serif);font-size:var(--fs);line-height:1.95;letter-spacing:.012em;text-align:justify}
.body .para{margin:0 0 1.05em;text-indent:2em}
.body .para:nth-child(-n+2){text-indent:2em}
.body blockquote{margin:1.3em 0;padding:.3em 0 .3em 1em;border-left:3px solid var(--line);color:var(--muted);font-style:italic}
.body .rule{border:0;border-top:1px solid var(--line);margin:2em auto;width:38%}
.body .bullet{margin:0 0 .5em;padding-left:1.2em;text-indent:-.2em}
.body code{font-family:ui-monospace,Consolas,monospace;font-size:.88em;background:rgba(127,127,127,.12);padding:1px 5px;border-radius:4px}
.md-h{font-family:var(--serif);margin:1.6em 0 .7em}
.pager{display:flex;justify-content:space-between;gap:14px;margin-top:44px;padding-top:22px;border-top:1px solid var(--line);font-size:13.5px}.pager a{padding:9px 14px;border:1px solid var(--line);border-radius:10px;max-width:47%}
.pager a:hover{border-color:var(--accent)}
.pager .dis{opacity:.4;pointer-events:none}
.cards{max-width:60rem;margin:0 auto;padding:52px 26px}
.cards h1{font-family:var(--serif);font-size:30px;margin:0 0 8px}
.cards p.lead{color:var(--muted);margin:0 0 30px;font-size:13.5px}
.card{display:block;background:var(--panel);border:1px solid var(--line);border-radius:14px;padding:18px 20px;margin-bottom:12px;box-shadow:var(--shadow)}
.card:hover{border-color:var(--accent)}
.card b{font-family:var(--serif);font-size:18px}
.card span{display:block;color:var(--muted);font-size:12.5px;margin-top:6px}
.hint{font-size:11.5px;color:var(--muted);padding:6px 2px}
.upd{position:fixed;left:50%;transform:translate(-50%,-140%);bottom:26px;z-index:60;display:flex;align-items:center;gap:10px;
  background:var(--accent);color:#fff;padding:10px 14px;border-radius:24px;font-size:13px;box-shadow:0 10px 30px rgba(0,0,0,.25);
  transition:transform .24s ease}
.upd.show{transform:translate(-50%,0)}
.upd button{border:0;background:#fff;color:var(--accent);font-weight:700;padding:4px 10px;border-radius:14px;cursor:pointer;font-size:12px}
.tog{display:flex;gap:6px}
@media(max-width:860px){
  .side{position:fixed;inset:0 auto 0 0;z-index:40;transform:translateX(-100%);transition:transform .22s;box-shadow:0 0 40px rgba(0,0,0,.2);width:82vw;flex-basis:auto}
  body.open .side{transform:none}
  .scrim{position:fixed;inset:0;background:rgba(0,0,0,.35);z-index:30;opacity:0;pointer-events:none;transition:opacity .2s}
  body.open .scrim{opacity:1;pointer-events:auto}
  article{padding:32px 20px 80px}
  .bar{padding:9px 14px}
  h2.chap{margin-bottom:14px}
}
"""

JS = """
const K='reader:'+location.pathname;
const root=document.documentElement;
root.dataset.theme=localStorage.getItem('reader:theme')||'';
root.style.setProperty('--fs',(localStorage.getItem('reader:fs')||'')+'px');
function toggleSide(){document.body.classList.toggle('open')}
function cycleTheme(){const o=['','dark','plain'];const c=o[(o.indexOf(root.dataset.theme)+1)%3];root.dataset.theme=c;localStorage.setItem('reader:theme',c);}
function fs(d){const cur=parseFloat(getComputedStyle(root).getPropertyValue('--fs'))||19;const n=Math.min(26,Math.max(15,cur+d));root.style.setProperty('--fs',n+'px');localStorage.setItem('reader:fs',n)}
function save(){localStorage.setItem(K,String(scrollY))}
addEventListener('scroll',()=>{
  const h=document.body.scrollHeight-innerHeight;
  const pg=document.getElementById('pg');
  if(pg){pg.style.width=(h>0?scrollY/h*100:100)+'%';}
  const pc=document.getElementById('pct');
  if(pc){pc.textContent=Math.round(h>0?scrollY/h*100:100)+'%';}
  clearTimeout(window._t);window._t=setTimeout(save,140);
},{passive:true});
// 监听写作台改动：mtime 变化或章节被删除时提示重载
(function(){
  const box=document.getElementById('upd');
  if(!box)return;
  const src=box.dataset.src, base=+box.dataset.mtime;
  if(location.search.indexOf('upd=1')>-1)box.classList.add('show');
  setInterval(async()=>{
    try{
      const r=await fetch(src,{cache:'no-store'});
      const j=await r.json();
      if(!j.exists){box.querySelector('.txt').textContent='本章已被写作台删除';box.classList.add('show');return;}
      if(j.mtime>base+0.0001){box.querySelector('.txt').textContent='本章已在写作台更新';box.classList.add('show');}
      else{box.classList.remove('show');}
    }catch(e){}
  },5000);
})();
addEventListener('load',()=>{const v=localStorage.getItem(K);if(v&&!location.hash)scrollTo(0,+v);});
addEventListener('keydown',e=>{
  if(e.target.tagName==='INPUT')return;
  const p=document.querySelector('.pager a[rel=prev]'),n=document.querySelector('.pager a[rel=next]');
  if(e.key==='ArrowLeft'&&p)location.href=p.href;
  if(e.key==='ArrowRight'&&n)location.href=n.href;
  if(e.key==='t'||e.key==='T')cycleTheme();
  if(e.key==='Escape')document.body.classList.remove('open');
});
"""


def esc(s):
    return html.escape(str(s))


def page(title, body, extra_head="", cls=""):
    return f"""<!doctype html><html lang="zh-CN"><head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="color-scheme" content="light dark">
<title>{esc(title)}</title><style>{CSS}</style>{extra_head}</head>
<body class="{cls}"><div class="wrap">{body}</div><script>{JS}</script></body></html>"""


def side_nav(book_id, chapters, current=None):
    groups = {}
    for c in chapters:
        groups.setdefault(c["vol"], []).append(c)
    parts = [f'<h1>{esc(book_title(os.path.join(PROJECTS, book_id)))}</h1>',
             f'<div class="sub">{len(chapters)} 章 · {sum(c["chars"] for c in chapters):,} 字</div>',
             '<div class="hint">← → 翻章 · T 换主题 · Esc 关目录</div>',
             '<div class="toc">']
    idx = 0
    for vol, cs in groups.items():
        parts.append(f'<div class="vol">{esc(vol)}</div>')
        for c in cs:
            on = " on" if current and c["file"] == current else ""
            href = f"/r/{urllib.parse.quote(book_id)}/{urllib.parse.quote(vol)}/{urllib.parse.quote(c['file'])}"
            parts.append(f'<a class="{on.strip()}" href="{href}"><span class="n">{idx + 1:02d}</span><span>{esc(c["title"])}</span></a>')
            idx += 1
    parts.append("</div>")
    return "".join(parts)


def render_index():
    books = list_books()
    cards = []
    for b in books:
        href = f"/b/{urllib.parse.quote(b['id'])}"
        cards.append(f'<a class="card" href="{href}"><b>{esc(b["title"])}</b>'
                     f'<span>{b["count"]} 章 · {b["chars"]:,} 字</span></a>')
    body = ('<main class="cards"><h1>书架</h1>'
            '<p class="lead">局域网只读阅读器 · 点开作品即可按卷目录阅读</p>'
            + ("".join(cards) or '<p class="lead">projects 目录下还没有正文。</p>') + "</main>")
    return page("书架", body)


def render_book(book_id, chapters, start=None):
    first = start or chapters[0]
    return redirect(f"/r/{urllib.parse.quote(book_id)}/{urllib.parse.quote(first['vol'])}/{urllib.parse.quote(first['file'])}")


def find_chapter(book_id, vol, filename):
    chapters = collect_chapters(book_id)
    for i, c in enumerate(chapters):
        if c["vol"] == vol and c["file"] == filename:
            return chapters, i
    return chapters, None


def render_chapter(book_id, vol, filename):
    chapters, i = find_chapter(book_id, vol, filename)
    if i is None:
        return 404, page("未找到", '<main class="cards"><h1>404</h1><p class="lead">章节不存在。</p></main>')
    cur = chapters[i]
    path = os.path.join(PROJECTS, book_id, "chapters", vol, filename)
    text = read_text(path)
    lines = text.splitlines()
    if lines and lines[0].strip().startswith("#"):
        lines = lines[1:]
    content = md_to_html("\n".join(lines))

    prev = chapters[i - 1] if i > 0 else None
    nxt = chapters[i + 1] if i + 1 < len(chapters) else None

    def link(c, label, rel):
        if not c:
            return f'<a class="dis">{label}</a>'
        return (f'<a rel="{rel}" href="/r/{urllib.parse.quote(book_id)}/{urllib.parse.quote(c["vol"])}/'
                f'{urllib.parse.quote(c["file"])}">{label} · {esc(c["title"])}</a>')

    mins = max(1, round(cur["chars"] / 450))
    bar = f"""<div class="bar">
<button class="btn" onclick="toggleSide()">☰ 目录</button>
<div class="grow"></div>
<span class="hint" id="pct">0%</span>
<span class="tog"><button class="btn" onclick="fs(-1)">A−</button><button class="btn" onclick="fs(1)">A+</button></span>
<button class="btn" onclick="cycleTheme()">◐ 主题</button>
<a class="btn" href="/">书架</a>
<div class="progress" id="pg"></div></div>"""

    article = f"""<main class="main">{bar}<article>
<h2 class="chap">{esc(cur["title"])}</h2>
<div class="meta"><span>{esc(vol)}</span><span>{cur["chars"]:,} 字</span><span>约 {mins} 分钟</span><span>第 {i + 1}/{len(chapters)} 章</span></div>
<div class="body">{content}</div>
<div class="pager">{link(prev, "← 上一章", "prev")}{link(nxt, "下一章 →", "next")}</div>
</article></main>"""

    side = f'<aside class="side">{side_nav(book_id, chapters, filename)}</aside><div class="scrim" onclick="toggleSide()"></div>'
    upd = (f'<div class="upd" id="upd" data-src="/m/{urllib.parse.quote(book_id)}/{urllib.parse.quote(vol)}/'
           f'{urllib.parse.quote(filename)}" data-mtime="{os.path.getmtime(path):.3f}">'
           '<span class="txt">本章已在写作台更新</span>'
           '<button onclick="localStorage.removeItem(K);location.reload()">重载</button></div>')
    return 200, page(f'{cur["title"]} · {book_title(os.path.join(PROJECTS, book_id))}', side + article + upd)


def redirect(loc):
    ascii_loc = urllib.parse.quote(urllib.parse.unquote(loc), safe="/")
    return 302, page("跳转", f'<main class="cards"><p class="lead"><a href="{loc}">继续</a></p></main>',
                     extra_head=(f'<meta http-equiv="refresh" content="0;url={loc}">'
                                 f'<meta name="loc" content="{ascii_loc}">'))


def location_of(body):
    m = re.search(r'<meta name="loc" content="([^"]+)"', body)
    return m.group(1) if m else "/"


class Handler(BaseHTTPRequestHandler):
    server_version = "Reader/1.0"

    def log_message(self, fmt, *args):
        pass

    def send_html(self, code, body, headers=None):
        raw = body.encode("utf-8", "replace")
        self.send_response(code)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(raw)

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        parts = [urllib.parse.unquote(p) for p in parsed.path.split("/") if p]
        try:
            if not parts or parts == ["index.html"]:
                return self.send_html(200, render_index())
            if parts[0] == "b" and len(parts) == 2:
                chapters = collect_chapters(parts[1])
                if not chapters:
                    return self.send_html(404, page("404", '<main class="cards"><h1>404</h1></main>'))
                code, body = render_book(parts[1], chapters)
                if code == 302:
                    return self.send_html(code, body, {"Location": location_of(body)})
                return self.send_html(code, body)
            if parts[0] == "r" and len(parts) == 4:
                code, body = render_chapter(parts[1], parts[2], parts[3])
                return self.send_html(code, body)
            if parts[0] == "raw" and len(parts) == 4:
                p = os.path.join(PROJECTS, parts[1], "chapters", parts[2], parts[3])
                if os.path.exists(p):
                    raw = read_text(p).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "text/plain; charset=utf-8")
                    self.send_header("Content-Length", str(len(raw)))
                    self.end_headers()
                    self.wfile.write(raw)
                    return
                return self.send_html(404, page("404", "<p>not found</p>"))
            if parts[0] == "m" and len(parts) == 4:
                p = os.path.join(PROJECTS, parts[1], "chapters", parts[2], parts[3])
                exists = os.path.exists(p)
                payload = '{"exists":%s,"mtime":%s}' % (
                    "true" if exists else "false",
                    f"{os.path.getmtime(p):.3f}" if exists else "0")
                raw = payload.encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Cache-Control", "no-store")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)
                return
            self.send_html(404, page("404", '<main class="cards"><h1>404</h1><p class="lead">没有这个页面。</p></main>'))
        except Exception as e:  # noqa: BLE001
            self.send_html(500, page("500", f'<main class="cards"><h1>500</h1><pre>{esc(e)}</pre></main>'))


def lan_ips():
    ips = set()
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("223.5.5.5", 80))
        ips.add(s.getsockname()[0])
        s.close()
    except OSError:
        pass
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            ip = info[4][0]
            if not ip.startswith("127."):
                ips.add(ip)
    except OSError:
        pass
    return sorted(ips)


def main():
    srv = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    print(f"阅读服务已启动，端口 {PORT}")
    print(f"  本机: http://127.0.0.1:{PORT}")
    for ip in lan_ips():
        print(f"  局域网: http://{ip}:{PORT}")
    print("Ctrl+C 停止")
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
