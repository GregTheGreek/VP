#!/usr/bin/env python3
import io
import re
import subprocess
import sys
import tokenize
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SKIPPED_SUFFIXES = {".md", ".lock", ".json", ".png", ".ico", ".svg", ".woff2", ".txt"}
SKIPPED_NAMES = {"LICENSE", "NOTICE", "THIRD_PARTY_NOTICES"}
SHELL_DIRECTIVE = re.compile(r"#\s*shellcheck\s")
GO_DIRECTIVE = re.compile(r"//go:[a-z]|// \+build ")


def is_ident(c):
    return c.isalnum() or c == "_"


def c_like(src, *, nested=False, raw_rust=False, rust_chars=False, go_raw=False, js=False):
    found = []
    i, n, line = 0, len(src), 1
    stack = []
    last = ""

    def skip_quoted(i, q):
        nonlocal line
        i += 1
        while i < n and src[i] != q:
            if src[i] == "\\":
                i += 1
            if i < n and src[i] == "\n":
                line += 1
            i += 1
        return i + 1

    while i < n:
        c = src[i]
        if c == "\n":
            line += 1
            i += 1
            continue
        if c.isspace():
            i += 1
            continue
        if src.startswith("//", i):
            j = src.find("\n", i)
            j = n if j < 0 else j
            found.append((line, src[i:j]))
            i = j
            continue
        if src.startswith("/*", i):
            start, depth, j = line, 1, i + 2
            while j < n and depth:
                if nested and src.startswith("/*", j):
                    depth, j = depth + 1, j + 2
                elif src.startswith("*/", j):
                    depth, j = depth - 1, j + 2
                else:
                    line += src[j] == "\n"
                    j += 1
            found.append((start, src[i:j].split("\n")[0]))
            i = j
            continue
        if raw_rust and c in "rb" and (i == 0 or not is_ident(src[i - 1])):
            m = re.compile(r"(?:br|r)(#*)\"").match(src, i)
            if m:
                end = src.find('"' + m.group(1), m.end())
                end = n if end < 0 else end
                line += src.count("\n", i, end)
                i = end + 1 + len(m.group(1))
                last = "x"
                continue
        if c == '"' or (c == "'" and not rust_chars):
            i = skip_quoted(i, c)
            last = "x"
            continue
        if c == "'" and rust_chars:
            if src.startswith("\\", i + 1):
                i = skip_quoted(i, "'")
            elif i + 2 < n and src[i + 2] == "'":
                i += 3
            else:
                i += 1
            last = "x"
            continue
        if c == "`" and go_raw:
            end = src.find("`", i + 1)
            end = n if end < 0 else end
            line += src.count("\n", i, end)
            i = end + 1
            last = "x"
            continue
        resume = js and c == "}" and stack and stack.pop() == "`"
        if js and (c == "`" or resume):
            i += 1
            while i < n and src[i] != "`":
                if src[i] == "\\":
                    i += 1
                elif src.startswith("${", i):
                    stack.append("`")
                    i += 1
                    break
                if i < n and src[i] == "\n":
                    line += 1
                i += 1
            i += 1
            last = "x"
            continue
        if js and c == "{" and stack:
            stack.append("{")
        if js and c == "/" and (last == "" or last in "(,=:[!&|?{};+-*%<>~^" or last in ("return", "typeof", "case")):
            i += 1
            in_class = False
            while i < n and (src[i] != "/" or in_class):
                if src[i] == "\\":
                    i += 1
                elif src[i] == "[":
                    in_class = True
                elif src[i] == "]":
                    in_class = False
                i += 1
            i += 1
            while i < n and src[i].isalpha():
                i += 1
            last = "x"
            continue
        if is_ident(c):
            j = i
            while j < n and is_ident(src[j]):
                j += 1
            last = src[i:j]
            i = j
            continue
        last = c
        i += 1
    return found


def rust(src):
    return c_like(src, nested=True, raw_rust=True, rust_chars=True)


def go(src):
    return [(l, t) for l, t in c_like(src, go_raw=True) if not GO_DIRECTIVE.match(t)]


def js(src):
    return c_like(src, js=True)


def css(src):
    return c_like(src)


def html(src):
    return [(src.count("\n", 0, m.start()) + 1, m.group(0)[:60]) for m in re.finditer(r"<!--.*?-->", src, re.S)]


def python(src):
    found = []
    for tok in tokenize.generate_tokens(io.StringIO(src).readline):
        if tok.type == tokenize.COMMENT and not (tok.start[0] == 1 and tok.string.startswith("#!")):
            found.append((tok.start[0], tok.string))
    return found


HEREDOC = re.compile(r"<<(-?)[ \t]*(?:'([^']+)'|\"([^\"]+)\"|\\?([A-Za-z_][A-Za-z0-9_]*))")


def shell(src, first_line=1):
    found = []
    lines = src.split("\n")
    pending = []
    state = []
    li = 0
    while li < len(lines):
        text = lines[li]
        lineno = li + first_line
        i = 0
        while i < len(text):
            c = text[i]
            mode = state[-1] if state else "code"
            if mode == "sq":
                if c == "'":
                    state.pop()
                i += 1
                continue
            if mode == "dq":
                if c == "\\":
                    i += 2
                    continue
                if c == '"':
                    state.pop()
                elif text.startswith("$(", i):
                    state.append("cmd")
                    i += 2
                    continue
                elif c == "`":
                    state.append("bq")
                i += 1
                continue
            if c == "\\":
                i += 2
                continue
            if c == "#" and (i == 0 or text[i - 1] in " \t;&|()"):
                if not (lineno == 1 and text.startswith("#!")) and not SHELL_DIRECTIVE.match(text, i):
                    found.append((lineno, text[i:]))
                break
            if c == "'":
                state.append("sq")
            elif text.startswith("$'", i):
                state.append("ansi")
                i += 2
                while i < len(text) and text[i] != "'":
                    i += 2 if text[i] == "\\" else 1
                state.pop()
            elif c == '"':
                state.append("dq")
            elif c == "`":
                if mode == "bq":
                    state.pop()
                else:
                    state.append("bq")
            elif text.startswith("$(", i):
                state.append("cmd")
                i += 2
                continue
            elif c == "(" and mode in ("cmd", "paren"):
                state.append("paren")
            elif c == ")" and mode in ("cmd", "paren"):
                state.pop()
            elif text.startswith("<<<", i):
                i += 3
                continue
            elif text.startswith("<<", i):
                m = HEREDOC.match(text, i)
                if m:
                    lang = "python" if "python" in text[:i] else None
                    pending.append((m.group(1) == "-", m.group(2) or m.group(3) or m.group(4), lang))
                    i = m.end()
                    continue
            i += 1
        li += 1
        for strip_tabs, delim, lang in pending:
            start = li
            while li < len(lines):
                body = lines[li].lstrip("\t") if strip_tabs else lines[li]
                li += 1
                if body == delim:
                    break
            found += embedded(lines[start : li - 1], start + first_line, lang)
        pending = []
    return found


def embedded(body, first_line, lang):
    head = body[0] if body else ""
    if lang == "python" or head.startswith("#!") and "python" in head:
        try:
            return [(l + first_line - 1, t) for l, t in python("\n".join(body) + "\n")]
        except (tokenize.TokenError, IndentationError, SyntaxError):
            return [(first_line, "embedded Python that does not tokenize")]
    if head.startswith("#!") and "sh" in head:
        return [(l + first_line - 1, t) for l, t in shell("\n".join(body)) if not t.startswith("#!")]
    return []


def sql(src):
    found = []
    for no, text in enumerate(src.split("\n"), 1):
        quote = None
        for i, c in enumerate(text):
            if quote:
                if c == quote:
                    quote = None
            elif c in "\"'":
                quote = c
            elif text.startswith("--", i) or text.startswith("/*", i):
                found.append((no, text[i:]))
                break
    return found


def hash_lines(src, starts=None):
    found = []
    for no, text in enumerate(src.split("\n"), 1):
        quote = None
        for i, c in enumerate(text):
            if quote:
                if c == "\\" and quote == '"':
                    continue
                if c == quote:
                    quote = None
            elif c in "\"'" and (starts is None or i == 0 or text[i - 1] in starts):
                quote = c
            elif c == "#" and (i == 0 or text[i - 1] in " \t"):
                if not (no == 1 and text.startswith("#!")):
                    found.append((no, text[i:]))
                break
    return found


def yaml(src):
    found = []
    lines = src.split("\n")
    i = 0
    while i < len(lines):
        text = lines[i]
        found += [(i + 1, t) for _, t in hash_lines(text, starts=" [,{:-")]
        m = re.match(r"^(\s*)(?:- )?([\w-]+):\s*[|>][-+]?\s*$", text)
        if m:
            indent = len(m.group(1))
            j = i + 1
            while j < len(lines) and (not lines[j].strip() or len(lines[j]) - len(lines[j].lstrip()) > indent):
                j += 1
            if m.group(2) == "run":
                found += shell("\n".join(lines[i + 1 : j]), first_line=i + 2)
            i = j
            continue
        i += 1
    return found


def patch(src):
    found = []
    path = None
    run = []

    def flush():
        if run and path and path.endswith(".go"):
            for l, t in go("\n".join(x for _, x in run)):
                found.append((run[l - 1][0], f"{path}: {t}"))
        run.clear()

    for no, text in enumerate(src.split("\n"), 1):
        if text.startswith("+++ "):
            flush()
            path = text[6:]
        elif text.startswith("+") and path:
            run.append((no, text[1:]))
        else:
            flush()
            if text.startswith("diff --git"):
                path = None
    flush()
    return found


def checker(path):
    if path.suffix in SKIPPED_SUFFIXES or path.name in SKIPPED_NAMES:
        return None
    suffix = path.suffix
    table = {".rs": rust, ".go": go, ".c": go, ".js": js, ".mjs": js, ".ts": js, ".css": css, ".html": html, ".py": python,
             ".sh": shell, ".yml": yaml, ".yaml": yaml, ".toml": hash_lines, ".env": hash_lines,
             ".schema": hash_lines, ".patch": patch, ".sha256": hash_lines, ".sql": sql}
    if path.name in {".gitignore", "allowed_signers"} or path.name.startswith("Dockerfile"):
        return hash_lines
    if suffix in table:
        return table[suffix]
    head = path.read_bytes()[:64]
    if head.startswith(b"#!") and (b"sh" in head.split(b"\n")[0]):
        return shell
    if head.startswith(b"#!") and b"python" in head.split(b"\n")[0]:
        return python
    return False


def main():
    files = subprocess.run(["git", "ls-files", "-z"], cwd=ROOT, capture_output=True, check=True).stdout.decode().split("\0")
    bad = 0
    for rel in filter(None, files):
        path = ROOT / rel
        if not path.is_file():
            continue
        check = checker(path)
        if check is None:
            continue
        if check is False:
            print(f"{rel}: no comment rules for this file type; add it to tests/lint/no-comments.py")
            bad += 1
            continue
        for line, text in check(path.read_text()):
            print(f"{rel}:{line}: {text.strip()[:100]}")
            bad += 1
    if bad:
        print(f"{bad} comment(s) found; see AGENTS.md (No comments)", file=sys.stderr)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
