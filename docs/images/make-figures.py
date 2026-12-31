#!/usr/bin/env python3
"""Draws the figures of the README and of contrib/README.md, each for a light and a dark page.
The times come from `e2e/run.sh measure`. Change them here after a new run, then run this file."""
import pathlib

# Milliseconds of one `git commit`: the middle one of 3 runs, each the median of 60 commits of each kind.
# The medians of 2026-12-31 were 9.8, 10.4, 9.9, then 20.2, 21.4, 21.6, then 39.4, 44.0, 42.4.
TIMES = [("No signature", 10, False), ("Key in ssh-agent", 21, False), ("Agent Sign", 42, True)]

W = 480
FONT = "-apple-system,BlinkMacSystemFont,'Segoe UI','Noto Sans',Helvetica,Arial,sans-serif"
MODES = {
    "light": dict(ink="#1f2328", soft="#59636e", line="#d1d9e0", card="#f6f8fa", quiet="#858e99", accent="#db6500"),
    "dark": dict(ink="#f0f6fc", soft="#9198a1", line="#3d444d", card="#151b23", quiet="#656c76", accent="#f0802a"),
}


def text(x, y, s, fill, size=15, weight=400, anchor="start"):
    return f'<text x="{x}" y="{y}" fill="{fill}" font-size="{size}" font-weight="{weight}" text-anchor="{anchor}">{s}</text>'


def bar(x, y, w, h, fill):
    """Square at the baseline, round at the end of the data."""
    return f'<path d="M{x} {y}h{w - 4}a4 4 0 0 1 4 4v{h - 8}a4 4 0 0 1-4 4h{4 - w}z" fill="{fill}"/>'


def arrow(x, y1, y2, c):
    d = 1 if y2 > y1 else -1
    return f'<path d="M{x} {y1}V{y2}M{x - 5} {y2 - 6 * d}L{x} {y2}L{x + 5} {y2 - 6 * d}" fill="none" stroke="{c}" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"/>'


def flow(m):
    cards = [("Coding agent", "Runs ssh and git as usual"), ("Relay, on your server", "Has no key that can sign for you"),
             ("Your iPhone or Mac", "Checks the request. Signs when you approve.")]
    out = []
    for i, (title, sub) in enumerate(cards):
        y = 1 + i * 128
        last = i == 2
        out.append(f'<rect x="1" y="{y}" width="{W - 2}" height="72" rx="10" fill="{m["card"]}" stroke="{m["accent"] if last else m["line"]}" stroke-width="{2 if last else 1}"/>')
        out.append(text(20, y + 31, title, m["ink"], 16, 600) + text(20, y + 54, sub, m["soft"]))
        if not last:
            out.append(arrow(120, y + 80, y + 120, m["soft"]) + text(134, y + 105, "Request", m["soft"]))
            out.append(arrow(300, y + 120, y + 80, m["accent"]) + text(314, y + 105, "Signature", m["soft"]))
    return 330, "The agent asks the relay. The relay asks your iPhone or Mac. The signature goes back the same way.", out


def cost(m):
    x, scale = 138, 300 / 43
    out = [text(0, 16, "Time of one git commit, in milliseconds", m["ink"], 16, 600),
           text(0, 38, "A test phone on the same machine approves at once.", m["soft"])]
    for i, (name, ms, main) in enumerate(TIMES):
        y = 58 + i * 34
        out.append(text(0, y + 15, name, m["ink"], 15, 600 if main else 400))
        out.append(bar(x, y, ms * scale, 20, m["accent"] if main else m["quiet"]))
        out.append(text(x + ms * scale + 8, y + 15, ms, m["ink"], 15, 600 if main else 400))
    out.append(f'<path d="M{x}.5 52V152" stroke="{m["line"]}"/>')
    return 156, "Median time of one git commit: " + ", ".join(f"{n} {ms} ms" for n, ms, _ in TIMES), out


def window(m):
    x, end, right = 0, 340, W
    out = [text(0, 16, "You approve 1 hour of SSH access", m["ink"], 16, 600)]
    rows = [("New logins", "Refused", False), ("Open session, with the session cap", "Ended", False),
            ("Open session, without the cap", "Can stay open", True)]
    for i, (name, after, stays) in enumerate(rows):
        y = 44 + i * 58
        out.append(text(0, y + 12, name, m["soft"]))
        out.append(bar(x, y + 22, end, 14, m["accent"]))
        if stays:
            out.append(f'<rect x="{end + 2}" y="{y + 22}" width="{right - end - 2}" height="14" fill="{m["quiet"]}"/>')
        out.append(text(right, y + 12, after, m["ink"], 15, 600, "end"))
    out.append(f'<path d="M{end + 1} 62V222" stroke="{m["soft"]}" stroke-width="1.5" stroke-dasharray="6 4"/>')
    out.append(text(0, 242, "Approved", m["soft"]) + text(end + 1, 242, "1 hour", m["soft"], anchor="middle"))
    return 248, "After 1 hour, the server refuses new logins. The session cap ends open sessions. Without it, they can stay open.", out


here = pathlib.Path(__file__).parent
for name, draw in {"flow": flow, "commit-time": cost, "access-window": window}.items():
    for mode, m in MODES.items():
        h, title, out = draw(m)
        (here / f"{name}-{mode}.svg").write_text(
            f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {h}" width="{W}" height="{h}" role="img" font-family="{FONT}">'
            f"<title>{title}</title>{''.join(out)}</svg>\n")
