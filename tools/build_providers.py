#!/usr/bin/env python3
"""Merges the provider catalogs of several GitHub repositories into one
deduplicated database.

    python3 -I tools/build_providers.py <dir holding the cloned repos>

Writes data/providers.json (every field, with sources) and
src/catalog/providers.zon (what the app compiles in). Nothing here is
invented: every value comes from a source, and a field no source states
stays empty. Dates are the sources' own verification dates.
"""
import json
import os
import re
import subprocess
import sys
from urllib.parse import urlparse

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
REPOS = {  # key: (clone directory, GitHub path)
    "nejib1": ("nejib1_Free-LLM", "nejib1/Free-LLM"),
    "mvalentsev": ("mvalentsev_awesome-free-ai-coding", "mvalentsev/awesome-free-ai-coding"),
    "surendranb": ("surendranb_free-inference", "surendranb/free-inference"),
    "paco": ("paco", "pacocartones/free-llm-api-hub"),
    "mnfst": ("mnfst", "mnfst/awesome-free-llm-apis"),
    "forzero": ("forzero", "for-the-zero/Free-LLM-Collection"),
    "openfree": ("open-free-llm-api_awesome-freellm-apis", "open-free-llm-api/awesome-freellm-apis"),
    "mrlupien": ("mrlupien-ai_free-llm-apis", "mrlupien-ai/free-llm-apis"),
    "freecoding": ("vava-nessa_free-coding-models", "vava-nessa/free-coding-models"),
    "freellmapi": ("tashfeenahmed_freellmapi", "tashfeenahmed/freellmapi"),
    "outerspace": ("OuterSpacee_free-ai-apis", "OuterSpacee/free-ai-apis"),
}
# Sources that list only what costs nothing, so a model they name is free.
FREE_MODEL_SOURCES = ("mnfst", "forzero", "freecoding")

# Different spellings of one service: source name (normalised) -> id.
ALIASES = {
    "googleaistudio": "google", "googlegemini": "google", "googlegeminiapi": "google",
    "googleaistudiogeminiapi": "google", "gemini": "google", "googlegeminiapiaistudio": "google",
}
HOST_IDS = {
    "generativelanguage.googleapis.com": "google", "openrouter.ai": "openrouter",
    "api.groq.com": "groq", "integrate.api.nvidia.com": "nvidia", "api.mistral.ai": "mistral",
    "api.cohere.ai": "cohere", "api.cohere.com": "cohere", "api.cerebras.ai": "cerebras",
    "api.sambanova.ai": "sambanova", "api.cloudflare.com": "cloudflare",
    "api-inference.modelscope.cn": "modelscope", "api.siliconflow.cn": "siliconflow",
    "api.siliconflow.com": "siliconflow", "router.huggingface.co": "huggingface",
    "api.z.ai": "zai", "open.bigmodel.cn": "bigmodel", "api.llm7.io": "llm7",
    "oai.endpoints.kepler.ai.cloud.ovh.net": "ovhcloud", "api.deepseek.com": "deepseek",
    "models.github.ai": "github-models", "opencode.ai": "opencode-zen",
}
LOCAL_HOSTS = ("localhost", "127.0.0.1", "0.0.0.0")


WINDOWS = ("rpm", "rph", "rpd", "rpmo", "tpm", "tph", "tpd", "tpmo")
PERIOD = {"s": None, "sec": None, "second": None, "min": "m", "minute": "m", "m": "m", "h": "h", "hr": "h", "hour": "h",
          "day": "d", "d": "d", "month": "mo", "mo": "mo", "30 days": "mo"}
NUMBER = r"(?<![\w$.,])(\d+(?:,\d{3})*(?:\.\d+)?)\s?([KkMB])?\+?"
LIMIT_FORMS = (
    (re.compile(NUMBER + r"\s*(RPM|RPH|RPD|TPM|TPH|TPD)\b", re.I), lambda m: m.group(3).lower()),
    (re.compile(NUMBER + r"\s*(?:free )?(req(?:uest)?s?|calls|tokens?)\s*(?:/|per |a )\s*(30 days|minute|min|hour|hr|h|day|month|mo)\b", re.I),
     lambda m: ("t" if m.group(3).lower().startswith("tok") else "r") + "p" + PERIOD[m.group(4).lower()]),
)


# A clause about money paid, another kind of model or a capacity that is not a
# free allowance. Its figures are not the free tier's.
NOT_FREE = re.compile(r"paid|payment method|with (?:a )?(?:\$|credit)|top-?up|billed|billing starts|keyed|premium|\bpro\b|tier [1-9]|up to|adaptive|from tier|identity|deposit|after any|embedding|whisper|video|image|audio|speech|upstream", re.I)


def free_clauses(text):
    return "\n".join(c for c in re.split(r"(?<=[a-z0-9)])\. |[;\n]|\u00b7", text or "") if not NOT_FREE.search(c) or re.search(r"no (?:credit card|payment method)|before (?:the first|any) ", c, re.I))


def parse_limits(text):
    """Figures a source states as requests or tokens per window. Where one
    text states two for a window, the smaller is kept."""
    out = {}
    for pattern, window in LIMIT_FORMS:
        for m in pattern.finditer(text or ""):
            # "5k in / 1k out tokens per hour" is not one figure.
            if re.search(r"\bin\s*/\s*$", text[:m.start()]):
                continue
            n = float(m.group(1).replace(",", "")) * {"": 1, "k": 1000, "m": 1_000_000, "b": 1_000_000_000}[(m.group(2) or "").lower()]
            w = window(m)
            if 0 < n < 4_000_000_000 and (w not in out or n < out[w]):
                out[w] = int(n)
    return out


def quota(e, repo, text, shared=None):
    """A provider-wide statement of limits; the numbers in it are kept."""
    if not text or "e.g." in text:
        return
    figures = parse_limits(free_clauses(text))
    if figures and repo not in e["quotas"]:
        if shared is None:
            shared = bool(re.search(r"shared|per account|account-wide|\btotal\b|all models", text, re.I))
        e["quotas"][repo] = dict(figures, shared=shared)


def model_quota(e, mid, repo, figures, shared=False):
    m = e["models"].get(mid)
    if m and figures and repo not in m["limits"]:
        m["limits"][repo] = dict(figures, shared=shared)


def load(base, repo, path):
    with open(os.path.join(base, REPOS[repo][0], path), encoding="utf-8") as f:
        return json.load(f)


def norm(name):
    name = re.sub(r"\(.*?\)", "", name.lower())
    return re.sub(r"[^a-z0-9]", "", re.sub(r"\b(api|ai studio|cloud|platform|inference|free)\b", "", name))


def clean_url(url):
    if not url:
        return ""
    url = url.strip().rstrip("/")
    for tail in ("/chat/completions", "/models"):
        if url.endswith(tail):
            url = url[: -len(tail)]
    p = urlparse(url)
    # Only plain https URLs (http for this machine) with no template parts:
    # a catalog entry must never send a key somewhere surprising.
    if p.scheme not in ("https", "http") or not p.hostname or "@" in p.netloc:
        return ""
    if p.scheme == "http" and p.hostname not in LOCAL_HOSTS:
        return ""
    if any(c in url for c in "<>{}$ \"'\\") or "YOUR_" in url.upper():
        return ""
    return url


class Db:
    def __init__(self):
        self.items = {}
        self.by_name = {}
        self.by_host = {}

    def entry(self, name, base_url="", website=""):
        base_url = clean_url(base_url)
        host = (urlparse(base_url).hostname or "") if base_url else ""
        n = norm(name)
        pid = HOST_IDS.get(host) or ALIASES.get(re.sub(r"[^a-z0-9]", "", name.lower())) or ALIASES.get(n)
        if not pid and host and host not in LOCAL_HOSTS:
            pid = self.by_host.get(host)
        if not pid:
            pid = self.by_name.get(n)
        if not pid:
            pid = re.sub(r"[^a-z0-9]+", "-", re.sub(r"\(.*?\)", "", name.lower())).strip("-") or "provider"
        e = self.items.setdefault(pid, {
            "id": pid, "name": name, "base_url": "", "website": "", "key_url": "",
            "keyless": None, "card_required": None, "tiers": {}, "limits": {},
            "openai_compatible": None, "models": {}, "sources": {}, "local": False, "quotas": {},
        })
        self.by_name.setdefault(n, pid)
        if host and host not in LOCAL_HOSTS:
            self.by_host.setdefault(host, pid)
        if host in LOCAL_HOSTS:
            e["local"] = True
        if base_url and not e["base_url"]:
            e["base_url"] = base_url
        if website and not e["website"] and website.startswith("https://"):
            e["website"] = website
        return e


def source(e, repo, date, url=""):
    e["sources"][repo] = {"repository": "https://github.com/" + REPOS[repo][1], "verified": date or "", "url": url or ""}


def model(e, mid, context=None, vision=None, repo=""):
    if not mid or not isinstance(mid, str) or len(mid) > 120 or any(c.isspace() for c in mid):
        return
    m = e["models"].setdefault(mid, {"id": mid, "context": 0, "vision": False, "sources": [], "limits": {}})
    if isinstance(context, int) and 0 < context < 100_000_000 and not m["context"]:
        m["context"] = context
    if vision:
        m["vision"] = True
    if repo not in m["sources"]:
        m["sources"].append(repo)


def tier(e, repo, value):
    if value:
        e["tiers"][repo] = value


def limit(e, repo, text):
    text = (text or "").strip()
    if text and text.lower() not in ("not published", "unknown", "n/a"):
        e["limits"][repo] = text[:600]


def read_nejib1(base, db):
    d = load(base, "nejib1", "data/providers.json")
    for p in d["providers"]:
        e = db.entry(p["name"], p.get("openai_base_url") or p.get("base_url"), p.get("website"))
        source(e, "nejib1", d.get("updated_at", "")[:10], p.get("url"))
        cat = p.get("category")
        tier(e, "nejib1", {"permanent": "permanent", "renewable": "permanent", "trial_credit": "trial"}.get(cat))
        limit(e, "nejib1", "; ".join(x for x in (p.get("rate_limit"), p.get("daily_limit"), p.get("credits")) if x and x != "Not published"))
        quota(e, "nejib1", "; ".join(x for x in (p.get("rate_limit"), p.get("daily_limit")) if x))
        if p.get("signup_requirement") == "credit_card":
            e["card_required"] = True
        if p.get("signup_requirement") == "no" and e["keyless"] is None:
            e["keyless"] = True
        if p.get("type") == "Local":
            e["local"] = True
        if p.get("openai_compatible") is not None:
            e["openai_compatible"] = bool(p["openai_compatible"])
        for m in p.get("models", []):
            if m.get("kind", "chat") == "chat":
                model(e, m.get("id"), m.get("context_tokens"), m.get("vision"), "nejib1")


def read_mvalentsev(base, db):
    d = load(base, "mvalentsev", "index.json")
    for p in d["entries"]:
        if p.get("archived"):
            continue
        api = p.get("api") or {}
        e = db.entry(p["name"], api.get("base_url"), p.get("url"))
        source(e, "mvalentsev", p.get("last_verified"), p.get("page"))
        tier(e, "mvalentsev", {"api-free-tier": "permanent", "aggregator": "permanent", "trial": "trial"}.get(p.get("category")))
        limit(e, "mvalentsev", p.get("limits"))
        quota(e, "mvalentsev", p.get("limits"))
        if p.get("card_required") is not None and e["card_required"] is None:
            e["card_required"] = bool(p["card_required"])
        if api.get("key_url", "").startswith("https://"):
            e["key_url"] = e["key_url"] or api["key_url"]
        if api.get("auth") == "none":
            e["keyless"] = True
        elif api.get("auth") == "api-key":
            e["keyless"] = False
        if api.get("openai_compatible") is not None:
            e["openai_compatible"] = bool(api["openai_compatible"])
        for mid in api.get("model_ids") or []:
            model(e, mid, None, None, "mvalentsev")


def read_surendranb(base, db):
    d = load(base, "surendranb", "data/providers.json")
    for p in d["providers"]:
        if p.get("dead"):
            continue
        e = db.entry(p["name"], p.get("base_url"), p.get("url"))
        source(e, "surendranb", p.get("verified"), p.get("docs_url") or p.get("url"))
        ft = p.get("free_type", "")
        tier(e, "surendranb", "trial" if "Trial" in ft else "promo" if "Promo" in ft else "permanent" if ft else None)
        limit(e, "surendranb", p.get("notes"))
        if p.get("card_required") is True:
            e["card_required"] = True
        for m in p.get("models", []):
            if m.get("modality", "text") in ("text", "code", "reasoning", "vision", "multimodal"):
                model(e, m.get("name"), m.get("context_tokens"), None, "surendranb")


def read_paco(base, db):
    d = load(base, "paco", "data/providers.json")
    for p in d["providers"]:
        if p.get("is_text_llm") is False:
            continue
        e = db.entry(p["name"], p.get("openai_base_url"), p.get("docs_url"))
        source(e, "paco", p.get("last_verified"), p.get("docs_url"))
        tier(e, "paco", "trial" if p.get("category") == "trial" else "permanent")
        limit(e, "paco", "; ".join(x for x in (p.get("free_tier"), p.get("rate_limits")) if isinstance(x, str)))
        quota(e, "paco", p.get("rate_limits") if isinstance(p.get("rate_limits"), str) else "")
        if p.get("card_required") is not None and e["card_required"] is None:
            e["card_required"] = bool(p["card_required"])
        if str(p.get("keys_url") or "").startswith("https://"):
            e["key_url"] = e["key_url"] or p["keys_url"]
        if p.get("openai_compatible") is not None:
            e["openai_compatible"] = bool(p["openai_compatible"])


def read_mnfst(base, db):
    d = load(base, "mnfst", "data.json")
    for p in d["providers"]:
        e = db.entry(p["name"], p.get("baseUrl"), "")
        source(e, "mnfst", d.get("lastUpdated"), p.get("url"))
        tier(e, "mnfst", "permanent")
        limit(e, "mnfst", p.get("description"))
        if str(p.get("url", "")).startswith("https://"):
            e["key_url"] = e["key_url"] or p["url"]
        for m in p.get("models", []):
            ctx = re.match(r"([\d.]+)([KM])", m.get("context") or "")
            n = int(float(ctx.group(1)) * (1000 if ctx.group(2) == "K" else 1_000_000)) if ctx else None
            if (m.get("modality") or "Text").lower().startswith(("text", "multimodal", "vision", "code")):
                model(e, m.get("id"), n, None, "mnfst")
                rate = m.get("rateLimit") or ""
                model_quota(e, m.get("id"), "mnfst", parse_limits(rate), "shared" in rate or "total" in rate)
        rates = {m.get("rateLimit") or "" for m in p.get("models", [])}
        if len(rates) == 1:
            quota(e, "mnfst", rates.pop())


def git_date(base, repo):
    return subprocess.run(["git", "-C", os.path.join(base, REPOS[repo][0]), "log", "-1", "--format=%cs"],
                          capture_output=True, text=True, check=True).stdout.strip()


def read_forzero(base, db):
    date = git_date(base, "forzero")
    for p in load(base, "forzero", "flc.json"):
        e = db.entry(p["name"], p.get("api"), p.get("website"))
        source(e, "forzero", date, p.get("website"))
        for g in p.get("groups") or []:
            r = g.get("ratelimits") or {}
            parts = [f"{r[k]} {k.upper()}" for k in ("rps", "rpm", "rph", "rpd", "rpmo", "tpm", "tph", "tpd", "tpmo") if k in r]
            limit(e, "forzero", ", ".join(parts))
            figures = {k: int(r[k]) for k in WINDOWS if isinstance(r.get(k), (int, float))}
            if isinstance(r.get("rps"), (int, float)):
                figures.setdefault("rpm", int(r["rps"] * 60))
            shared = bool(r.get("shared"))
            if shared and figures and "forzero" not in e["quotas"]:
                e["quotas"]["forzero"] = dict(figures, shared=True)
            for mid, m in (g.get("models") or {}).items():
                m = m or {}
                model(e, mid, m.get("ctx_length"), m.get("vision"), "forzero")
                model_quota(e, mid, "forzero", figures, shared)


def read_openfree(base, db):
    d = load(base, "openfree", "status.json")
    for p in d["providers"]:
        e = db.entry(p["provider"], p.get("base_url"), "")
        source(e, "openfree", d.get("catalog_updated_at"), p.get("api_key_url"))
        tier(e, "openfree", "permanent")
        if str(p.get("api_key_url", "")).startswith("https://"):
            e["key_url"] = e["key_url"] or p["api_key_url"]


def read_mrlupien(base, db):
    with open(os.path.join(base, REPOS["mrlupien"][0], "README.md"), encoding="utf-8") as f:
        text = f.read()
    date = git_date(base, "mrlupien")
    row = re.compile(r"^\| \[\*\*(.+?)\*\*\]\((\S+?)\) \| `(.+?)` \|.*\| `(\S+?)` \| \[Get Key.*?\]\((\S+?)\) \|$", re.M)
    for name, page, lim, url, key in row.findall(text):
        e = db.entry(name, url, "")
        source(e, "mrlupien", date, page)
        tier(e, "mrlupien", "permanent")
        limit(e, "mrlupien", lim)
        quota(e, "mrlupien", lim)
        if key.startswith("https://"):
            e["key_url"] = e["key_url"] or key


def read_text(base, repo, path):
    with open(os.path.join(base, REPOS[repo][0], path), encoding="utf-8") as f:
        return f.read()


def js_string(block, field):
    m = re.search(r"\b" + field + r":\s*'((?:\\.|[^'\\])*)'", block)
    return m.group(1).replace("\\n", " ").replace("\\'", "'") if m else ""


def read_freecoding(base, db):
    date = git_date(base, "freecoding")
    code = "\n".join(l for l in read_text(base, "freecoding", "sources.js").splitlines() if not l.lstrip().startswith("//"))
    lists = {name: re.findall(r"\['([^']+)',\s*'[^']*',\s*'[^']*',\s*'[^']*',\s*'([^']*)'\]", body)
             for name, body in re.findall(r"export const (\w+) = \[(.*?)\n\]", code, re.S)}
    meta = read_text(base, "freecoding", "src/core/provider-metadata.js")
    blocks = {k: b for k, b in re.findall(r"\n  '?([\w-]+)'?: \{\n(.*?)\n  \},", meta, re.S)}
    table = code[code.index("export const sources = {"):]
    for key, body in re.findall(r"\n  '?([\w-]+)'?: \{\n(.*?)\n  \},", table, re.S):
        name, url, var = js_string(body, "name"), js_string(body, "url"), re.search(r"models:\s*(\w+)", body)
        if not name or not var:
            continue
        info = blocks.get(key, "")
        signup = js_string(info, "signupUrl")
        e = db.entry(name, url, "")
        source(e, "freecoding", date, signup)
        said = js_string(body, "quota")
        tier(e, "freecoding", "trial" if re.search(r"trial|one-time", said, re.I) else "permanent" if said.startswith("Free") else None)
        text = js_string(info, "rateLimits") or said
        limit(e, "freecoding", text)
        quota(e, "freecoding", text + " " + js_string(info, "detailedLimits"))
        if signup.startswith("https://"):
            e["key_url"] = e["key_url"] or signup
        if "noKeyNeeded: true" in info and e["keyless"] is None:
            e["keyless"] = True
        for mid, ctx in lists.get(var.group(1), []):
            n = re.match(r"([\d.]+)([kM])", ctx)
            model(e, mid, int(float(n.group(1)) * (1000 if n.group(2) == "k" else 1_000_000)) if n else None, None, "freecoding")


def read_freellmapi_providers(base, db):
    date = git_date(base, "freellmapi")
    code = read_text(base, "freellmapi", "server/src/providers/index.ts")
    for body in re.findall(r"new OpenAICompatProvider\(\{(.*?)\}\)\)", code, re.S):
        body = "\n".join(l for l in body.splitlines() if not l.lstrip().startswith("//"))
        name, url = js_string(body, "name"), js_string(body, "baseUrl")
        if not name or not url:
            continue
        e = db.entry(name, url, "")
        source(e, "freellmapi", date)
        if re.search(r"keyless:\s*true", body) and e["keyless"] is None:
            e["keyless"] = True


# freellmapi's platform names where they differ from ids here.
PLATFORMS = {"zhipu": "zai", "ovh": "ovhcloud", "opencode": "opencode-zen", "kilo": "kilo-code"}


def read_freellmapi_limits(base, db):
    """Per-model limits from its bundled migrations. These are older than the
    other sources (its live catalog is a hosted service not used here), so
    they only fill models nobody else states a limit for, and add no model."""
    code = read_text(base, "freellmapi", "server/src/db/migrations/20260101_000000_legacy_baseline.ts")
    row = re.compile(r"\['([\w-]+)',\s*'([^']+)',\s*'[^']*',\s*\d+,\s*\d+,\s*'\w+',\s*(\d+|null),\s*(\d+|null),\s*(\d+|null),\s*(\d+|null)")
    for platform, mid, *values in row.findall(code):
        e = db.items.get(PLATFORMS.get(platform, platform))
        m = e and e["models"].get(mid)
        if not m:
            continue
        figures = {k: int(v) for k, v in zip(("rpm", "rpd", "tpm", "tpd"), values) if v != "null"}
        if figures:
            m["limits"]["freellmapi"] = dict(figures, shared=False)


def read_outerspace(base, db):
    """Adds what it says of free tiers to providers already known; it gives no
    API address, so it adds none."""
    date = git_date(base, "outerspace")
    text = read_text(base, "outerspace", "README.md")
    for heading in ("LLM / Text Generation", "Multi-Modal Aggregators"):
        part = text.split("\n## " + heading, 1)
        if len(part) < 2:
            continue
        for name, page, said in re.findall(r"^\| \[(.+?)\]\((\S+?)\) \|[^|]*\| ([^|]+?) \|", part[1].split("\n## ", 1)[0], re.M):
            pid = ALIASES.get(re.sub(r"[^a-z0-9]", "", name.lower())) or db.by_name.get(norm(name))
            e = db.items.get(pid)
            if not e:
                continue
            source(e, "outerspace", date, page)
            limit(e, "outerspace", said)
            quota(e, "outerspace", said)


def consensus(tiers):
    """The cautious reading: a tier any two sources call a trial, or the only
    source does, is not advertised as permanent."""
    values = list(tiers.values())
    if not values:
        return "unknown"
    counts = {v: values.count(v) for v in set(values)}
    order = ["trial", "promo", "permanent"]  # ties go to the more cautious
    return max(counts, key=lambda v: (counts[v], -order.index(v)))


def zon_str(s):
    out = []
    for ch in s:
        if ch in '"\\':
            out.append("\\" + ch)
        elif ch == "\n":
            out.append(" ")
        elif ord(ch) < 32 or ord(ch) == 127:
            continue
        else:
            out.append(ch)
    return '"' + "".join(out) + '"'


PRIORITY = ["groq", "google", "cerebras", "openrouter", "nvidia", "mistral", "sambanova",
            "cloudflare", "cohere", "zai", "llm7", "ovhcloud", "modelscope", "siliconflow"]
LIMIT_ORDER = ["freecoding", "mnfst", "mvalentsev", "outerspace", "paco", "nejib1", "mrlupien", "surendranb", "forzero"]
QUOTA_ORDER = ["freecoding", "mnfst", "forzero", "outerspace", "mvalentsev", "paco", "nejib1", "mrlupien"]
MODEL_QUOTA_ORDER = ["mnfst", "forzero", "freellmapi"]


def pick(found, order):
    return next((found[k] for k in order if k in found), None)


def zon_quota(q):
    parts = [".%s = %d" % (w, q[w]) for w in WINDOWS if w in q]
    if q.get("shared"):
        parts.append(".shared = true")
    return ".{ %s }" % ", ".join(parts)


def free_model(pid, m):
    if re.search(r"(:free|/free|-free)$", m["id"]):
        return True
    # A marketplace sells models too: only the marked ones are free there.
    if pid in ("openrouter", "kilo-code"):
        return False
    return any(s in FREE_MODEL_SOURCES for s in m["sources"])


def hints(pid, models):
    """The few model facts compiled in. Which models exist, their context and
    price come from the provider's own list at run time; kept here is only what
    that list does not say: a free tier's limits, and that a model whose id
    does not show it is free. A marketplace publishes prices, so needs only a
    short ranking: which of its free models the sources name most, for
    rotation to try first while they are still listed."""
    if pid in ("openrouter", "kilo-code"):
        return [m for m in models if m["free"]][:6]
    kept = [m for m in models if m["quota"] or (m["free"] and not re.search(r"(:free|/free|-free)$", m["id"]))]
    # Something to ask for where the provider has no list.
    return kept[:60] or models[:3]


def zon_model(pid, m):
    parts = [".id = %s" % zon_str(m["id"])]
    if m["free"]:
        parts.append(".free = true")
    if m["quota"]:
        parts.append(".quota = %s" % zon_quota(m["quota"]))
    return ".{ %s }" % ", ".join(parts)


def main():
    base = sys.argv[1]
    db = Db()
    for read in (read_mvalentsev, read_nejib1, read_surendranb, read_paco, read_mnfst,
                 read_forzero, read_openfree, read_mrlupien, read_freecoding,
                 read_freellmapi_providers, read_outerspace, read_freellmapi_limits):
        read(base, db)

    out = []
    for e in db.items.values():
        e["tier"] = "local" if e["local"] else consensus(e["tiers"])
        e["verified"] = max((s["verified"] for s in e["sources"].values()), default="")
        # A base URL with an account or deployment placeholder was dropped by
        # clean_url, so what is left can be called as it stands.
        e["runnable"] = bool(e["base_url"]) and e["openai_compatible"] is not False
        out.append(e)
    rank = {p: i for i, p in enumerate(PRIORITY)}
    out.sort(key=lambda e: (not e["runnable"], rank.get(e["id"], len(rank)), -len(e["sources"]), e["id"]))

    full = []
    for e in out:
        f = dict(e)
        for m in e["models"].values():
            m["free"] = free_model(e["id"], m)
            m["quota"] = pick(m["limits"], MODEL_QUOTA_ORDER)
        f["models"] = sorted(e["models"].values(), key=lambda m: (not m["free"], -len(m["sources"]), m["id"]))
        f["quota"] = pick(e["quotas"], QUOTA_ORDER)
        # Where models are stated to differ, one figure for all would be wrong.
        distinct = {json.dumps(m["quota"], sort_keys=True) for m in f["models"] if m["quota"] and m["free"]}
        if f["quota"] and not f["quota"].get("shared") and len(distinct) > 1:
            f["quota"] = None
        full.append(f)
    meta = {k: {"repository": "https://github.com/" + v[1], "commit_date": git_date(base, k)} for k, v in REPOS.items()}
    os.makedirs(os.path.join(ROOT, "data"), exist_ok=True)
    with open(os.path.join(ROOT, "data/providers.json"), "w", encoding="utf-8") as f:
        json.dump({"sources": meta, "provider_count": len(full),
                   "model_count": sum(len(p["models"]) for p in full), "providers": full},
                  f, indent=1, ensure_ascii=False, sort_keys=False)
        f.write("\n")

    lines = ["// Generated by tools/build_providers.py from data/providers.json. Do not edit.", ".{"]
    for p in full:
        # Servers on this computer are listed by hand in catalog.zig.
        if not p["runnable"] or p["local"]:
            continue
        text = next((p["limits"][k] for k in LIMIT_ORDER if k in p["limits"]), "")
        text = " ".join(text.replace("`", "").split())
        if len(text) > 220:
            text = text[:217].rsplit(" ", 1)[0] + "..."
        keyless = p["local"] or p["keyless"] is True
        models = ", ".join(zon_model(p["id"], m) for m in hints(p["id"], p["models"]))
        lines.append("    .{ .id = %s, .name = %s, .base_url = %s, .key_url = %s, .tier = .%s, .keyless = %s, .card = %s, .verified = %s, .sources = %d, .limits = %s,%s .models = .{%s} }," % (
            zon_str(p["id"]), zon_str(p["name"]), zon_str(p["base_url"]),
            zon_str(p["key_url"] or p["website"]), p["tier"], "true" if keyless else "false",
            "true" if p["card_required"] else "false", zon_str(p["verified"]), len(p["sources"]),
            zon_str(text), " .quota = %s," % zon_quota(p["quota"]) if p["quota"] else "", models))
    lines.append("}")
    os.makedirs(os.path.join(ROOT, "src/catalog"), exist_ok=True)
    with open(os.path.join(ROOT, "src/catalog/providers.zon"), "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    runnable = [p for p in full if p["runnable"]]
    print(f"{len(full)} providers ({len(runnable)} callable), {sum(len(p['models']) for p in full)} models")
    for t in ("permanent", "trial", "promo", "local", "unknown"):
        print(f"  {t}: {sum(p['tier'] == t for p in full)}")
    print("multi-source:", sum(len(p["sources"]) > 1 for p in full))
    app = [p for p in runnable if not p["local"]]
    print("in the app:", len(app), "| with numeric limits:", sum(bool(p["quota"]) or any(m["quota"] for m in p["models"]) for p in app),
          "| free models:", sum(m["free"] for p in app for m in p["models"]))


if __name__ == "__main__":
    main()
