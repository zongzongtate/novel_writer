#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""局域网阅读服务（手机/桌面自适应）：只读展示 projects/ 与 archive/ 下的作品正文，沉浸式排版与实时追更。"""

import datetime
import html
import io
import json
import os
import re
import socket
import sys
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = os.path.dirname(os.path.abspath(__file__))
PROJECTS = os.path.join(ROOT, "projects")
ARCHIVE = os.path.join(ROOT, "archive")
PORT = int(os.environ.get("READER_PORT", "8899"))
STUDIO_PORT = int(os.environ.get("STUDIO_PORT", "8787"))

sys.stdout = io.TextIOWrapper(sys.stdout.buffer, encoding="utf-8", errors="replace")
sys.stderr = io.TextIOWrapper(sys.stderr.buffer, encoding="utf-8", errors="replace")

CHAPTER_RE = re.compile(r"^第\s*0*(\d+)\s*章")


def scope_root(scope):
    return ARCHIVE if scope == "a" else PROJECTS


def safe_join(base, *parts):
    base_real = os.path.realpath(base)
    target = os.path.realpath(os.path.join(base_real, *parts))
    if target == base_real or target.startswith(base_real + os.sep):
        return target
    return None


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


def fmt_mtime(ts):
    if not ts:
        return ""
    now = datetime.datetime.now().timestamp()
    diff = max(0, now - ts)
    if diff < 60:
        return "刚刚更新"
    if diff < 3600:
        return f"{int(diff // 60)} 分钟前"
    if diff < 86400:
        return f"{int(diff // 3600)} 小时前"
    return datetime.datetime.fromtimestamp(ts).strftime("%m-%d %H:%M")


def collect_chapters(book_id, scope="p"):
    base = safe_join(scope_root(scope), book_id, "chapters")
    items = []
    if not base or not os.path.isdir(base):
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


def list_books(scope="p"):
    root = scope_root(scope)
    out = []
    if not os.path.isdir(root):
        return out
    for name in sorted(os.listdir(root)):
        d = os.path.join(root, name)
        if not os.path.isdir(d) or not os.path.isdir(os.path.join(d, "chapters")):
            continue
        chapters = collect_chapters(name, scope)
        if chapters:
            latest = chapters[-1]
            out.append({
                "scope": scope,
                "id": name,
                "title": book_title(d),
                "count": len(chapters),
                "chars": sum(c["chars"] for c in chapters),
                "latest_title": latest["title"],
                "latest_mtime": max(c["mtime"] for c in chapters),
            })
    out.sort(key=lambda b: b["latest_mtime"], reverse=True)
    return out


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


def chapter_url(scope, book_id, vol, fn):
    prefix = "/ar/" if scope == "a" else "/r/"
    return f"{prefix}{urllib.parse.quote(book_id)}/{urllib.parse.quote(vol)}/{urllib.parse.quote(fn)}"


def book_url(scope, book_id):
    prefix = "/ab/" if scope == "a" else "/b/"
    return f"{prefix}{urllib.parse.quote(book_id)}"


CSS = """
:root{
  --bg:#f6f1e7; --panel:#fffdf8; --ink:#2b2620; --muted:#857b6f;
  --accent:#9c5b3c; --line:#e4dccd; --shadow:0 2px 14px rgba(60,45,30,.08);
  --fs:19px; --lh:1.95;
  --serif:"Songti SC","Source Han Serif SC","Noto Serif SC","STSong",Georgia,serif;
  --sans:"PingFang SC","Microsoft YaHei","Noto Sans SC",system-ui,sans-serif;
  --body-font:var(--serif);
}
html[data-theme="green"]{--bg:#e5efe4;--panel:#edf5ec;--ink:#233126;--muted:#687a6b;--accent:#2f7d53;--line:#cde0cc;--shadow:0 2px 14px rgba(30,60,35,.08);}
html[data-theme="dark"]{--bg:#131519;--panel:#1b1e24;--ink:#cfd5de;--muted:#7e8694;--accent:#d29468;--line:#2a2e37;--shadow:0 2px 16px rgba(0,0,0,.45);}
html[data-theme="plain"]{--bg:#ffffff;--panel:#fafafa;--ink:#1b1b1b;--muted:#7e7e7e;--accent:#2c6cb0;--line:#e8e8e8;--shadow:0 1px 10px rgba(0,0,0,.06);}
html[data-font="sans"]{--body-font:var(--sans);}
*{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
html,body{margin:0;background:var(--bg);color:var(--ink);font-family:var(--sans);-webkit-font-smoothing:antialiased;transition:background .18s,color .18s}
a{color:var(--accent);text-decoration:none}

.wrap{display:flex;min-height:100vh}
.side{
  width:300px;flex:0 0 300px;background:var(--panel);border-right:1px solid var(--line);
  position:sticky;top:0;height:100vh;display:flex;flex-direction:column;padding:18px 14px 20px;
}
.side-head{flex-shrink:0}
.side h1{font-size:17px;margin:0 0 4px;font-family:var(--serif);line-height:1.35}
.side .sub{font-size:12px;color:var(--muted);margin-bottom:10px}
.toc-tools{display:flex;gap:6px;margin-bottom:10px}
.toc-tools input{
  flex:1;min-width:0;border:1px solid var(--line);background:var(--bg);color:var(--ink);
  border-radius:8px;padding:6px 9px;font-size:13px;outline:none;font-family:var(--sans);
}
.toc-tools input:focus{border-color:var(--accent)}
.toc-scroll{flex:1;overflow-y:auto;-webkit-overflow-scrolling:touch;padding-bottom:30px}
.vol{font-size:11px;letter-spacing:.08em;color:var(--muted);margin:14px 0 6px;font-weight:700}
.toc a{display:flex;gap:7px;align-items:baseline;padding:8px 9px;border-radius:8px;font-size:13.5px;color:var(--ink);line-height:1.45}
.toc a:hover{background:color-mix(in srgb,var(--accent) 10%,transparent)}
.toc a.on{background:color-mix(in srgb,var(--accent) 16%,transparent);color:var(--accent);font-weight:700}
.toc a .n{font-size:11px;color:var(--muted);min-width:24px;font-variant-numeric:tabular-nums}
.toc a .t{flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.toc a .c{font-size:10.5px;color:var(--muted);flex-shrink:0}

.main{flex:1;min-width:0;display:flex;flex-direction:column}
.bar{
  position:sticky;top:0;z-index:20;display:flex;align-items:center;gap:8px;
  padding:calc(9px + env(safe-area-inset-top)) 18px 9px;
  background:color-mix(in srgb,var(--bg) 90%,transparent);backdrop-filter:blur(12px);-webkit-backdrop-filter:blur(12px);
  border-bottom:1px solid var(--line);transition:transform .22s ease,opacity .22s ease;
}
.bar-title{font-size:13px;font-weight:600;color:var(--ink);overflow:hidden;text-overflow:ellipsis;white-space:nowrap;flex:1;min-width:0}
.btn{
  border:1px solid var(--line);background:var(--panel);color:var(--ink);font-size:12.5px;
  padding:6px 11px;border-radius:20px;cursor:pointer;font-family:var(--sans);white-space:nowrap;
  display:inline-flex;align-items:center;gap:4px;
}
.btn:hover{border-color:var(--accent);color:var(--accent)}
.btn.primary{background:var(--accent);border-color:var(--accent);color:#fff}
.progress{position:absolute;left:0;bottom:-1px;height:2px;background:var(--accent);width:0;transition:width .08s linear}

article{max-width:46rem;width:100%;margin:0 auto;padding:38px 26px 110px}
h2.chap{font-family:var(--serif);font-size:clamp(22px,3.1vw,32px);line-height:1.35;margin:0 0 10px;font-weight:700;letter-spacing:.01em}
.meta{display:flex;gap:12px;flex-wrap:wrap;font-size:12.5px;color:var(--muted);margin-bottom:26px;padding-bottom:16px;border-bottom:1px solid var(--line)}
.body{font-family:var(--body-font);font-size:var(--fs);line-height:var(--lh);letter-spacing:.015em;text-align:justify;word-break:break-word}
.body .para{margin:0 0 1.05em;text-indent:2em}
.body blockquote{margin:1.3em 0;padding:.35em 0 .35em 1em;border-left:3px solid var(--accent);color:var(--muted);font-style:italic}
.body .rule{border:0;border-top:1px solid var(--line);margin:2em auto;width:38%}
.body .bullet{margin:0 0 .55em;padding-left:1.2em;text-indent:-.2em}
.body code{font-family:ui-monospace,Consolas,monospace;font-size:.88em;background:rgba(127,127,127,.13);padding:1px 5px;border-radius:4px}
.md-h{font-family:var(--serif);margin:1.5em 0 .7em}

.pager{display:flex;justify-content:space-between;gap:12px;margin-top:42px;padding-top:20px;border-top:1px solid var(--line);font-size:13.5px}
.pager a{padding:11px 14px;border:1px solid var(--line);background:var(--panel);border-radius:12px;max-width:48%;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.pager a:hover{border-color:var(--accent)}
.pager .dis{opacity:.38;pointer-events:none}

/* Fixed Bottom Reading Bar */
.bbar{
  position:fixed;left:0;right:0;bottom:0;z-index:25;
  display:flex;align-items:center;justify-content:space-around;gap:4px;
  padding:6px 8px calc(6px + env(safe-area-inset-bottom));
  background:color-mix(in srgb,var(--panel) 94%,transparent);backdrop-filter:blur(14px);-webkit-backdrop-filter:blur(14px);
  border-top:1px solid var(--line);transition:transform .22s ease,opacity .22s ease;
}
.bbar .bb{
  flex:1;max-width:110px;border:none;background:transparent;color:var(--ink);
  display:flex;flex-direction:column;align-items:center;justify-content:center;gap:2px;
  padding:5px 4px;border-radius:10px;cursor:pointer;font-size:11px;font-family:var(--sans);
}
.bbar .bb .bi{font-size:17px;line-height:1.1}
.bbar .bb:active,.bbar .bb:hover{background:color-mix(in srgb,var(--accent) 12%,transparent);color:var(--accent)}
.bbar .bb.dis{opacity:.35;pointer-events:none}
body.immersive .bar{transform:translateY(-110%);opacity:0;pointer-events:none}
body.immersive .bbar{transform:translateY(110%);opacity:0;pointer-events:none}
body.immersive .sheet{transform:translateY(110%);opacity:0;pointer-events:none}

/* Typography Settings Bottom Sheet */
.sheet-scrim{position:fixed;inset:0;background:rgba(0,0,0,.35);z-index:45;opacity:0;pointer-events:none;transition:opacity .2s}
body.sheet-open .sheet-scrim{opacity:1;pointer-events:auto}
.sheet{
  position:fixed;left:50%;bottom:0;transform:translate(-50%,110%);z-index:50;
  width:min(520px,100%);background:var(--panel);border-top:1px solid var(--line);
  border-radius:18px 18px 0 0;padding:18px 18px calc(22px + env(safe-area-inset-bottom));
  box-shadow:0 -12px 36px rgba(0,0,0,.22);transition:transform .24s ease;
}
body.sheet-open .sheet{transform:translate(-50%,0)}
.sheet-row{display:flex;align-items:center;gap:10px;margin-bottom:14px}
.sheet-row:last-child{margin-bottom:0}
.sheet-lbl{font-size:12.5px;color:var(--muted);width:54px;flex-shrink:0}
.sheet-opts{flex:1;display:flex;gap:8px;flex-wrap:wrap;align-items:center}
.swatch{
  flex:1;min-width:62px;padding:8px 6px;border-radius:10px;border:2px solid var(--line);
  font-size:12px;font-weight:600;cursor:pointer;text-align:center;
}
.swatch.on{border-color:var(--accent);box-shadow:0 0 0 1px var(--accent)}
.pill{
  flex:1;padding:7px 8px;border-radius:9px;border:1px solid var(--line);
  background:var(--bg);color:var(--ink);font-size:12.5px;font-weight:600;cursor:pointer;text-align:center;
}
.pill.on{border-color:var(--accent);color:var(--accent);background:color-mix(in srgb,var(--accent) 12%,transparent)}
input[type="range"]{flex:1;accent-color:var(--accent)}

/* Bookshelf Page */
.shelf-wrap{max-width:56rem;width:100%;margin:0 auto;padding:calc(24px + env(safe-area-inset-top)) 18px 70px}
.shelf-top{display:flex;align-items:center;justify-content:space-between;gap:10px;margin-bottom:8px;flex-wrap:wrap}
.shelf-top h1{font-family:var(--serif);font-size:28px;margin:0}
.lead{color:var(--muted);margin:0 0 22px;font-size:13px;line-height:1.5}
.card{
  background:var(--panel);border:1px solid var(--line);border-radius:14px;padding:16px 18px;
  margin-bottom:12px;box-shadow:var(--shadow);display:flex;flex-direction:column;gap:10px;
}
.card-main{display:flex;align-items:flex-start;justify-content:space-between;gap:12px}
.card b{font-family:var(--serif);font-size:18px;color:var(--ink);display:block;line-height:1.35}
.card .cmeta{color:var(--muted);font-size:12.5px;margin-top:4px;line-height:1.5}
.card-acts{display:flex;gap:8px;flex-wrap:wrap;align-items:center}
.resume-btn{display:none}
.sec-title{font-size:13px;font-weight:700;color:var(--muted);margin:26px 0 10px;letter-spacing:.05em}

/* Live Update / New Chapter Toast */
.upd{
  position:fixed;left:50%;transform:translate(-50%,160%);bottom:calc(68px + env(safe-area-inset-bottom));
  z-index:60;display:flex;align-items:center;gap:10px;max-width:92vw;
  background:var(--accent);color:#fff;padding:10px 14px;border-radius:24px;font-size:13px;
  box-shadow:0 10px 30px rgba(0,0,0,.28);transition:transform .24s ease;
}
.upd.newchap{background:#248a5b}
.upd.show{transform:translate(-50%,0)}
.upd a,.upd button{border:0;background:#fff;color:#1b1b1b;font-weight:700;padding:5px 11px;border-radius:14px;cursor:pointer;font-size:12px;white-space:nowrap}

.hint{font-size:11.5px;color:var(--muted)}
.scrim{display:none}
@media(min-width:861px){
  .bbar{left:300px;justify-content:center;gap:14px}
  .upd{left:calc(50% + 150px)}
}
@media(max-width:860px){
  .side{
    position:fixed;inset:0 auto 0 0;z-index:40;transform:translateX(-100%);
    transition:transform .22s ease;box-shadow:0 0 40px rgba(0,0,0,.25);
    width:84vw;max-width:340px;flex-basis:auto;
    padding-top:calc(18px + env(safe-area-inset-top));
    padding-bottom:calc(18px + env(safe-area-inset-bottom));
  }
  body.open .side{transform:none}
  .scrim{display:block;position:fixed;inset:0;background:rgba(0,0,0,.38);z-index:35;opacity:0;pointer-events:none;transition:opacity .2s}
  body.open .scrim{opacity:1;pointer-events:auto}
  article{padding:24px 18px 96px}
  .bar{padding:calc(8px + env(safe-area-inset-top)) 12px 8px}
  h2.chap{margin-bottom:12px}
  .pager a{font-size:12.5px;padding:10px 10px}
}
"""

JS = """
const K_SCROLL = 'reader:scroll:' + location.pathname;
const root = document.documentElement;

function applyPrefs(){
  const th = localStorage.getItem('reader:theme') || '';
  const fn = localStorage.getItem('reader:font') || 'serif';
  const fs = parseFloat(localStorage.getItem('reader:fs')) || 19;
  const lh = parseFloat(localStorage.getItem('reader:lh')) || 1.95;
  root.dataset.theme = th;
  root.dataset.font = fn;
  root.style.setProperty('--fs', fs + 'px');
  root.style.setProperty('--lh', String(lh));
  const fsSlider = document.getElementById('fsRange');
  const fsVal = document.getElementById('fsVal');
  if(fsSlider) fsSlider.value = String(fs);
  if(fsVal) fsVal.textContent = fs + 'px';
  document.querySelectorAll('.swatch[data-th]').forEach(el => el.classList.toggle('on', el.dataset.th === th));
  document.querySelectorAll('.pill[data-lh]').forEach(el => el.classList.toggle('on', Math.abs(parseFloat(el.dataset.lh) - lh) < 0.05));
  document.querySelectorAll('.pill[data-font]').forEach(el => el.classList.toggle('on', el.dataset.font === fn));
  const sw = document.getElementById('swipeToggle');
  if(sw){
    const on = localStorage.getItem('reader:swipe') !== '0';
    sw.classList.toggle('on', on);
    sw.textContent = on ? '左右滑动翻章：开' : '左右滑动翻章：关';
  }
}
applyPrefs();

function setTheme(th){ localStorage.setItem('reader:theme', th); applyPrefs(); }
function cycleTheme(){
  const o = ['', 'green', 'dark', 'plain'];
  setTheme(o[(o.indexOf(root.dataset.theme || '') + 1) % o.length]);
}
function setFont(f){ localStorage.setItem('reader:font', f); applyPrefs(); }
function setLh(v){ localStorage.setItem('reader:lh', String(v)); applyPrefs(); }
function setFs(v){
  const n = Math.min(28, Math.max(15, parseInt(v, 10) || 19));
  localStorage.setItem('reader:fs', String(n));
  applyPrefs();
}
function stepFs(d){ setFs((parseFloat(localStorage.getItem('reader:fs')) || 19) + d); }
function toggleSwipe(){
  const cur = localStorage.getItem('reader:swipe') !== '0';
  localStorage.setItem('reader:swipe', cur ? '0' : '1');
  applyPrefs();
}
function openStudio(){
  const p = document.body.dataset.studioPort || '8787';
  const host = location.hostname || '127.0.0.1';
  location.href = 'http://' + host + ':' + p + '/';
}
function toggleSide(force){
  const open = typeof force === 'boolean' ? force : !document.body.classList.contains('open');
  document.body.classList.toggle('open', open);
  if(open){
    document.body.classList.remove('sheet-open');
    const cur = document.querySelector('.toc a.on');
    if(cur) setTimeout(() => cur.scrollIntoView({block:'center', behavior:'smooth'}), 120);
  }
}
function toggleSheet(force){
  const open = typeof force === 'boolean' ? force : !document.body.classList.contains('sheet-open');
  document.body.classList.toggle('sheet-open', open);
  if(open) document.body.classList.remove('open');
}

// TOC search filter & reverse order
function filterToc(q){
  const kw = String(q || '').trim().toLowerCase();
  document.querySelectorAll('.toc a').forEach(a => {
    a.style.display = (!kw || a.textContent.toLowerCase().includes(kw)) ? 'flex' : 'none';
  });
}
function reverseToc(){
  const toc = document.getElementById('tocList');
  if(!toc) return;
  const groups = [...toc.querySelectorAll('.vol-group')].reverse();
  groups.forEach(g => {
    const links = [...g.querySelectorAll('a')].reverse();
    links.forEach(a => g.appendChild(a));
    toc.appendChild(g);
  });
}

// Save reading position & update bookshelf last-read pointer
function saveProgress(){
  const h = Math.max(1, document.body.scrollHeight - innerHeight);
  const pct = Math.min(100, Math.max(0, Math.round(scrollY / h * 100)));
  localStorage.setItem(K_SCROLL, String(Math.round(scrollY)));
  const bookKey = document.body.dataset.bookKey;
  if(bookKey){
    localStorage.setItem('reader:last:' + bookKey, JSON.stringify({
      url: location.pathname,
      title: document.body.dataset.chapTitle || '',
      pct: pct,
      ts: Date.now()
    }));
  }
}

addEventListener('scroll', () => {
  const h = document.body.scrollHeight - innerHeight;
  const ratio = h > 0 ? Math.min(1, Math.max(0, scrollY / h)) : 1;
  const pg = document.getElementById('pg');
  if(pg) pg.style.width = (ratio * 100) + '%';
  const pc = document.getElementById('pct');
  if(pc) pc.textContent = Math.round(ratio * 100) + '%';
  clearTimeout(window._st);
  window._st = setTimeout(saveProgress, 160);
}, {passive: true});

addEventListener('load', () => {
  // Hydrate Bookshelf "Continue Reading" buttons
  document.querySelectorAll('.card[data-book-key]').forEach(card => {
    try{
      const raw = localStorage.getItem('reader:last:' + card.dataset.bookKey);
      if(!raw) return;
      const info = JSON.parse(raw);
      const btn = card.querySelector('.resume-btn');
      if(btn && info && info.url){
        btn.href = info.url;
        btn.textContent = '▶ 继续阅读 · ' + (info.title || '上次进度') + (info.pct ? ' (' + info.pct + '%)' : '');
        btn.style.display = 'inline-flex';
      }
    }catch(e){}
  });
  // Restore chapter scroll
  if(document.body.dataset.bookKey){
    const v = localStorage.getItem(K_SCROLL);
    if(v && !location.hash) scrollTo(0, +v);
    saveProgress();
  }
});

// Tap center of reading body -> toggle immersive full-screen mode
(function(){
  const bodyEl = document.querySelector('.body');
  if(!bodyEl) return;
  bodyEl.addEventListener('click', (e) => {
    if(e.target.closest('a,button,input')) return;
    if(window.getSelection && window.getSelection().toString().trim()) return;
    if(document.body.classList.contains('sheet-open')){ toggleSheet(false); return; }
    if(document.body.classList.contains('open')){ toggleSide(false); return; }
    document.body.classList.toggle('immersive');
  });
})();

// Swipe left/right to turn chapter (mobile friendly with accidental-swipe guard)
(function(){
  const art = document.querySelector('article');
  if(!art) return;
  let sx = 0, sy = 0, st = 0;
  art.addEventListener('touchstart', (e) => {
    if(e.touches.length !== 1) return;
    sx = e.touches[0].clientX;
    sy = e.touches[0].clientY;
    st = Date.now();
  }, {passive: true});
  art.addEventListener('touchend', (e) => {
    if(localStorage.getItem('reader:swipe') === '0') return;
    if(!sx || Date.now() - st > 650) return;
    if(window.getSelection && window.getSelection().toString().trim()) return;
    const t = e.changedTouches[0];
    const dx = t.clientX - sx, dy = t.clientY - sy;
    sx = 0;
    if(Math.abs(dx) < 75 || Math.abs(dx) < Math.abs(dy) * 2.1) return;
    const prev = document.querySelector('.pager a[rel=prev]');
    const next = document.querySelector('.pager a[rel=next]');
    if(dx < 0 && next) location.href = next.href;
    if(dx > 0 && prev) location.href = prev.href;
  }, {passive: true});
})();

// Live polling: detect studio edits OR brand-new next chapter dropped by Auto-Loop!
(function(){
  const box = document.getElementById('upd');
  if(!box) return;
  const src = box.dataset.src, base = +box.dataset.mtime;
  const hadNext = box.dataset.hasNext === '1';
  setInterval(async () => {
    try{
      const r = await fetch(src, {cache:'no-store'});
      const j = await r.json();
      if(!j.exists){
        box.classList.remove('newchap');
        box.querySelector('.txt').textContent = '本章已被写作台移出或删除';
        box.querySelector('.act').outerHTML = '<button class="act" onclick="location.href=\'/\'">回书架</button>';
        box.classList.add('show');
        return;
      }
      if(!hadNext && j.next_url){
        box.classList.add('newchap');
        box.querySelector('.txt').textContent = '✨ 新章已落盘：' + (j.next_title || '下一章');
        box.querySelector('.act').outerHTML = '<a class="act" href="' + j.next_url + '">立即追更 →</a>';
        box.classList.add('show');
        return;
      }
      if(j.mtime > base + 0.001){
        box.classList.remove('newchap');
        box.querySelector('.txt').textContent = '本章已在写作台更新';
        box.querySelector('.act').outerHTML = '<button class="act" onclick="location.reload()">重载</button>';
        box.classList.add('show');
      }
    }catch(e){}
  }, 6000);
})();

addEventListener('keydown', e => {
  if(e.target.tagName === 'INPUT' || e.target.tagName === 'TEXTAREA') return;
  const p = document.querySelector('.pager a[rel=prev]'), n = document.querySelector('.pager a[rel=next]');
  if(e.key === 'ArrowLeft' && p) location.href = p.href;
  if(e.key === 'ArrowRight' && n) location.href = n.href;
  if(e.key === 't' || e.key === 'T') cycleTheme();
  if(e.key === 'Escape'){ toggleSide(false); toggleSheet(false); }
});
"""


def esc(s):
    return html.escape(str(s))


def page(title, body, extra_head="", body_attrs=""):
    return f"""<!doctype html><html lang="zh-CN"><head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="color-scheme" content="light dark">
<title>{esc(title)}</title><style>{CSS}</style>{extra_head}</head>
<body data-studio-port="{STUDIO_PORT}" {body_attrs}>{body}<script>{JS}</script></body></html>"""


def side_nav(scope, book_id, chapters, current_vol=None, current_file=None):
    groups = {}
    for c in chapters:
        groups.setdefault(c["vol"], []).append(c)
    bdir = safe_join(scope_root(scope), book_id) or ""
    parts = [
        '<div class="side-head">',
        f'<h1>{esc(book_title(bdir))}</h1>',
        f'<div class="sub">{len(chapters)} 章 · {sum(c["chars"] for c in chapters):,} 字{" · 已归档" if scope == "a" else ""}</div>',
        '<div class="toc-tools">'
        '<input type="search" placeholder="搜索章名/章号..." oninput="filterToc(this.value)" />'
        '<button class="btn" style="padding:5px 9px;border-radius:8px;" title="切换正序/倒序" onclick="reverseToc()">⇅</button>'
        '</div></div>',
        '<div class="toc-scroll"><div class="toc" id="tocList">'
    ]
    idx = 0
    for vol, cs in groups.items():
        parts.append(f'<div class="vol-group"><div class="vol">{esc(vol)} ({len(cs)})</div>')
        for c in cs:
            on = "on" if (c["vol"] == current_vol and c["file"] == current_file) else ""
            href = chapter_url(scope, book_id, vol, c["file"])
            parts.append(
                f'<a class="{on}" href="{href}"><span class="n">{idx + 1:02d}</span>'
                f'<span class="t">{esc(c["title"])}</span><span class="c">{c["chars"]}字</span></a>'
            )
            idx += 1
        parts.append('</div>')
    parts.append("</div></div>")
    return "".join(parts)


def render_book_cards(books):
    cards = []
    for b in books:
        href = book_url(b["scope"], b["id"])
        bkey = f"{b['scope']}:{b['id']}"
        cards.append(
            f'<div class="card" data-book-key="{esc(bkey)}">'
            f'<div class="card-main"><div>'
            f'<a href="{href}"><b>{esc(b["title"])}</b></a>'
            f'<div class="cmeta">{b["count"]} 章 · {b["chars"]:,} 字 · 最新：{esc(b["latest_title"])} · {esc(fmt_mtime(b["latest_mtime"]))}</div>'
            f'</div></div>'
            f'<div class="card-acts">'
            f'<a class="btn primary resume-btn" href="{href}">▶ 继续阅读</a>'
            f'<a class="btn" href="{href}">从头阅读</a>'
            f'</div></div>'
        )
    return "".join(cards)


def render_index():
    active_books = list_books("p")
    archived_books = list_books("a")
    active_html = render_book_cards(active_books) or '<p class="lead">projects 目录下还没有可阅读的正文章节。</p>'
    arch_html = ""
    if archived_books:
        arch_html = (
            f'<details style="margin-top:24px;"><summary class="sec-title" style="cursor:pointer;">📦 已归档作品（{len(archived_books)} 本 · 只读）</summary>'
            f'<div style="margin-top:10px;">{render_book_cards(archived_books)}</div></details>'
        )
    body = (
        '<main class="shelf-wrap">'
        '<div class="shelf-top"><h1>📚 书架</h1>'
        '<div style="display:flex;gap:8px;">'
        '<button class="btn" onclick="cycleTheme()">◐ 主题</button>'
        '<button class="btn primary" onclick="openStudio()">✍️ 写作台</button>'
        '</div></div>'
        '<p class="lead">局域网只读阅读器 · 支持手机沉浸式阅读、排版调节与写作台自动追更</p>'
        + active_html + arch_html +
        '</main>'
    )
    return page("书架 · Novel Reader", body)


def render_book_redirect(scope, book_id, chapters):
    first = chapters[0]
    return redirect(chapter_url(scope, book_id, first["vol"], first["file"]))


def find_chapter(scope, book_id, vol, filename):
    chapters = collect_chapters(book_id, scope)
    for i, c in enumerate(chapters):
        if c["vol"] == vol and c["file"] == filename:
            return chapters, i
    return chapters, None


def render_chapter(scope, book_id, vol, filename):
    chapters, i = find_chapter(scope, book_id, vol, filename)
    if i is None:
        return 404, page("未找到", '<main class="shelf-wrap"><h1>404</h1><p class="lead">章节不存在。<a href="/">返回书架</a></p></main>')
    cur = chapters[i]
    path = safe_join(scope_root(scope), book_id, "chapters", vol, filename)
    if not path or not os.path.exists(path):
        return 404, page("未找到", '<main class="shelf-wrap"><h1>404</h1><p class="lead">文件不存在。</p></main>')
    text = read_text(path)
    lines = text.splitlines()
    if lines and lines[0].strip().startswith("#"):
        lines = lines[1:]
    content = md_to_html("\n".join(lines))

    prev = chapters[i - 1] if i > 0 else None
    nxt = chapters[i + 1] if i + 1 < len(chapters) else None

    def pager_link(c, label, rel):
        if not c:
            return f'<a class="dis">{label}</a>'
        return f'<a rel="{rel}" href="{chapter_url(scope, book_id, c["vol"], c["file"])}">{label} · {esc(c["title"])}</a>'

    prev_href = chapter_url(scope, book_id, prev["vol"], prev["file"]) if prev else ""
    next_href = chapter_url(scope, book_id, nxt["vol"], nxt["file"]) if nxt else ""
    bdir = safe_join(scope_root(scope), book_id) or ""
    b_title = book_title(bdir)
    mins = max(1, round(cur["chars"] / 450))

    bar = (
        '<div class="bar">'
        '<a class="btn" href="/">← 书架</a>'
        f'<div class="bar-title">{esc(cur["title"])}</div>'
        '<span class="hint" id="pct">0%</span>'
        '<div class="progress" id="pg"></div></div>'
    )

    article = (
        f'<main class="main">{bar}<article>'
        f'<h2 class="chap">{esc(cur["title"])}</h2>'
        f'<div class="meta"><span>{esc(vol)}</span><span>{cur["chars"]:,} 字</span><span>约 {mins} 分钟</span><span>第 {i + 1}/{len(chapters)} 章</span></div>'
        f'<div class="body">{content}</div>'
        f'<div class="pager">{pager_link(prev, "← 上一章", "prev")}{pager_link(nxt, "下一章 →", "next")}</div>'
        '<p class="hint" style="text-align:center;margin-top:20px;">轻点正文可收起/唤出工具栏 · 支持左右滑动翻章</p>'
        '</article></main>'
    )

    prev_bb = f'<a class="bb" href="{prev_href}"><span class="bi">←</span><span>上一章</span></a>' if prev else '<span class="bb dis"><span class="bi">←</span><span>无上章</span></span>'
    next_bb = f'<a class="bb" href="{next_href}"><span class="bi">→</span><span>下一章</span></a>' if nxt else '<span class="bb dis"><span class="bi">→</span><span>最新章</span></span>'
    bbar = (
        '<nav class="bbar">'
        '<button class="bb" onclick="toggleSide()"><span class="bi">☰</span><span>目录</span></button>'
        f'{prev_bb}'
        '<button class="bb" onclick="toggleSheet()"><span class="bi">Aa</span><span>排版</span></button>'
        f'{next_bb}'
        '<button class="bb" onclick="openStudio()"><span class="bi">✍️</span><span>写作台</span></button>'
        '</nav>'
    )

    sheet = (
        '<div class="sheet-scrim" onclick="toggleSheet(false)"></div>'
        '<div class="sheet">'
        '<div class="sheet-row"><span class="sheet-lbl">背景</span><div class="sheet-opts">'
        '<button class="swatch" data-th="" style="background:#f6f1e7;color:#2b2620" onclick="setTheme(\'\')">纸感黄</button>'
        '<button class="swatch" data-th="green" style="background:#e5efe4;color:#233126" onclick="setTheme(\'green\')">豆沙绿</button>'
        '<button class="swatch" data-th="dark" style="background:#131519;color:#cfd5de" onclick="setTheme(\'dark\')">暗夜黑</button>'
        '<button class="swatch" data-th="plain" style="background:#ffffff;color:#1b1b1b" onclick="setTheme(\'plain\')">纯白</button>'
        '</div></div>'
        '<div class="sheet-row"><span class="sheet-lbl">字号</span><div class="sheet-opts">'
        '<button class="btn" onclick="stepFs(-1)">A−</button>'
        '<input id="fsRange" type="range" min="15" max="28" value="19" oninput="setFs(this.value)" />'
        '<button class="btn" onclick="stepFs(1)">A+</button>'
        '<span class="hint" id="fsVal" style="min-width:34px;text-align:right">19px</span>'
        '</div></div>'
        '<div class="sheet-row"><span class="sheet-lbl">行距</span><div class="sheet-opts">'
        '<button class="pill" data-lh="1.65" onclick="setLh(1.65)">紧凑</button>'
        '<button class="pill" data-lh="1.95" onclick="setLh(1.95)">舒适</button>'
        '<button class="pill" data-lh="2.25" onclick="setLh(2.25)">宽松</button>'
        '</div></div>'
        '<div class="sheet-row"><span class="sheet-lbl">字体</span><div class="sheet-opts">'
        '<button class="pill" data-font="serif" onclick="setFont(\'serif\')">宋体（纸书感）</button>'
        '<button class="pill" data-font="sans" onclick="setFont(\'sans\')">黑体（屏显）</button>'
        '</div></div>'
        '<div class="sheet-row"><span class="sheet-lbl">手势</span><div class="sheet-opts">'
        '<button class="pill" id="swipeToggle" onclick="toggleSwipe()">左右滑动翻章：开</button>'
        '</div></div>'
        '</div>'
    )

    side = f'<aside class="side">{side_nav(scope, book_id, chapters, vol, filename)}</aside><div class="scrim" onclick="toggleSide(false)"></div>'
    status_src = f'/api/status/{scope}/{urllib.parse.quote(book_id)}/{urllib.parse.quote(vol)}/{urllib.parse.quote(filename)}'
    upd = (
        f'<div class="upd" id="upd" data-src="{status_src}" data-mtime="{os.path.getmtime(path):.3f}" data-has-next="{"1" if nxt else "0"}">'
        '<span class="txt">本章已在写作台更新</span>'
        '<button class="act" onclick="location.reload()">重载</button></div>'
    )
    body_attrs = f'data-book-key="{esc(scope + ":" + book_id)}" data-chap-title="{esc(cur["title"])}"'
    return 200, page(f'{cur["title"]} · {b_title}', f'<div class="wrap">{side}{article}</div>{bbar}{sheet}{upd}', body_attrs=body_attrs)


def redirect(loc):
    ascii_loc = urllib.parse.quote(urllib.parse.unquote(loc), safe="/")
    return 302, page("跳转", f'<main class="shelf-wrap"><p class="lead"><a href="{loc}">继续</a></p></main>',
                     extra_head=(f'<meta http-equiv="refresh" content="0;url={loc}">'
                                 f'<meta name="loc" content="{ascii_loc}">'))


def location_of(body):
    m = re.search(r'<meta name="loc" content="([^"]+)"', body)
    return m.group(1) if m else "/"


class Handler(BaseHTTPRequestHandler):
    server_version = "Reader/2.0"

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

    def send_json(self, code, obj):
        raw = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(raw)))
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
            if parts[0] in ("b", "ab") and len(parts) == 2:
                scope = "a" if parts[0] == "ab" else "p"
                chapters = collect_chapters(parts[1], scope)
                if not chapters:
                    return self.send_html(404, page("404", '<main class="shelf-wrap"><h1>404</h1><p class="lead">该作品暂无已落盘章节。<a href="/">返回书架</a></p></main>'))
                code, body = render_book_redirect(scope, parts[1], chapters)
                if code == 302:
                    return self.send_html(code, body, {"Location": location_of(body)})
                return self.send_html(code, body)
            if parts[0] in ("r", "ar") and len(parts) == 4:
                scope = "a" if parts[0] == "ar" else "p"
                code, body = render_chapter(scope, parts[1], parts[2], parts[3])
                return self.send_html(code, body)
            if parts[0] == "raw" and len(parts) == 4:
                p = safe_join(PROJECTS, parts[1], "chapters", parts[2], parts[3])
                if p and os.path.exists(p):
                    raw = read_text(p).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "text/plain; charset=utf-8")
                    self.send_header("Content-Length", str(len(raw)))
                    self.end_headers()
                    if self.command != "HEAD":
                        self.wfile.write(raw)
                    return
                return self.send_html(404, page("404", "<p>not found</p>"))
            if parts[0] == "api" and len(parts) == 6 and parts[1] == "status":
                scope, book_id, vol, fn = parts[2], parts[3], parts[4], parts[5]
                p = safe_join(scope_root(scope), book_id, "chapters", vol, fn)
                exists = bool(p and os.path.exists(p))
                next_url = ""
                next_title = ""
                if exists:
                    chapters, idx = find_chapter(scope, book_id, vol, fn)
                    if idx is not None and idx + 1 < len(chapters):
                        nc = chapters[idx + 1]
                        next_url = chapter_url(scope, book_id, nc["vol"], nc["file"])
                        next_title = nc["title"]
                return self.send_json(200, {
                    "exists": exists,
                    "mtime": round(os.path.getmtime(p), 3) if exists else 0,
                    "next_url": next_url,
                    "next_title": next_title,
                })
            if parts[0] == "m" and len(parts) == 4:
                p = safe_join(PROJECTS, parts[1], "chapters", parts[2], parts[3])
                exists = bool(p and os.path.exists(p))
                return self.send_json(200, {
                    "exists": exists,
                    "mtime": round(os.path.getmtime(p), 3) if exists else 0,
                })
            self.send_html(404, page("404", '<main class="shelf-wrap"><h1>404</h1><p class="lead">没有这个页面。<a href="/">返回书架</a></p></main>'))
        except Exception as e:  # noqa: BLE001
            self.send_html(500, page("500", f'<main class="shelf-wrap"><h1>500</h1><pre>{esc(e)}</pre></main>'))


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
            if not ip.startswith("127.") and not ip.startswith("169.254."):
                ips.add(ip)
    except OSError:
        pass
    return sorted(ips)


def main():
    srv = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    print(f"阅读服务 V2 已启动，端口 {PORT}")
    print(f"  本机: http://127.0.0.1:{PORT}")
    for ip in lan_ips():
        print(f"  手机/局域网: http://{ip}:{PORT}")
    print("Ctrl+C 停止")
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
