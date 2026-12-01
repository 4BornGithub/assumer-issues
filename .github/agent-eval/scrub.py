# scrub.py <dir>: removes token-like strings from every text file under <dir>, in place, before eval.sh publishes it.
# The exact secret values come from SCRUB_A / SCRUB_B (the eval token and the GitHub token). Exits 1 if a secret
# value is still present afterwards, so publish refuses to push. Prints nothing.
import os
import re
import sys

root = sys.argv[1]
secrets = [v for v in (os.environ.get("SCRUB_A", ""), os.environ.get("SCRUB_B", "")) if len(v) >= 8]

patterns = [
    # Authorization headers and key=value / "key": "value" pairs that name a token, secret, key or password.
    re.compile(r"(?i)(bearer|basic)\s+[A-Za-z0-9._~+/=-]{12,}"),
    re.compile(r"(?i)((?:token|secret|password|api[_-]?key|authorization)[\"']?\s*[:=]\s*[\"']?)[^\s\"',}]{8,}"),
    # GitHub, npm, OpenAI/Anthropic-style and JWT tokens.
    re.compile(r"\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|npm_[A-Za-z0-9]{20,})"),
    re.compile(r"\bsk-[A-Za-z0-9_-]{20,}"),
    re.compile(r"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"),
    # Assumer console tokens (CI tokens included) are 32 random bytes in base64url: 43 characters, no prefix.
    # Only runs that mix letters and digits, so plain words and paths are left alone.
    re.compile(r"(?<![A-Za-z0-9_-])[A-Za-z0-9_-]{43}(?![A-Za-z0-9_-])"),
]


def token_like(m: re.Match) -> str:
    s = m.group(0)
    return "[REDACTED]" if re.search(r"[0-9]", s) and re.search(r"[A-Za-z]", s) else s


def scrub(text: str) -> str:
    for s in secrets:
        text = text.replace(s, "[REDACTED]")
    text = patterns[0].sub(lambda m: m.group(1) + " [REDACTED]", text)
    text = patterns[1].sub(lambda m: m.group(1) + "[REDACTED]", text)
    for p in patterns[2:-1]:
        text = p.sub("[REDACTED]", text)
    text = patterns[-1].sub(token_like, text)
    return text


leaked = False
for dirpath, _, files in os.walk(root):
    for name in files:
        path = os.path.join(dirpath, name)
        try:
            with open(path, "rb") as f:
                raw = f.read()
        except OSError:
            continue
        if b"\0" in raw[:8192]:
            # Binary (a screenshot or recording): it cannot be scrubbed, so one holding a secret is dropped.
            if any(s.encode() in raw for s in secrets):
                os.remove(path)
            continue
        text = raw.decode("utf-8", errors="replace")
        clean = scrub(text)
        if clean != text:
            with open(path, "w", encoding="utf-8", newline="") as f:
                f.write(clean)
        if any(s in clean for s in secrets):
            leaked = True

sys.exit(1 if leaked else 0)
