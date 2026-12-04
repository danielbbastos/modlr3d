#!/usr/bin/env python3
"""Keep the copies of the AI-modelling text identical, and build the
Claude Desktop extension.

Single sources:
  openshape3d/Agent/ModelingGuide.md          the modelling guide (bundled in the app)
  openshape3d/Agent/MCPTools.json             the tool catalog the app serves

Derived (checked in, never edited by hand):
  integrations/claude-desktop/server/tools.json           offline tool list for the extension
  openshape3d/Agent/OpenShape3D.mcpb                      the extension (a zip), bundled in the app

Local only (`.claude/` is gitignored): when a checkout has the Claude Code
skill `.claude/skills/model-openshape3d/SKILL.md`, its body (everything after
the frontmatter) is rewritten from the guide. `--check` only warns when it
has drifted (it is not in the repo, so it never fails CI).

    python3 scripts/sync_ai_resources.py            # rewrite the derived files
    python3 scripts/sync_ai_resources.py --check    # exit 1 if any is stale (CI / tests)
"""
import io, os, sys, zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
EXT = os.path.join(ROOT, "integrations", "claude-desktop")


def read(path, mode="r"):
    with open(os.path.join(ROOT, path), mode, **({} if "b" in mode else {"encoding": "utf-8"})) as f:
        return f.read()


LOCAL_SKILL = ".claude/skills/model-openshape3d/SKILL.md"


def local_skill():
    """The local skill's frontmatter over the guide, or None when the checkout has no skill."""
    if not os.path.exists(os.path.join(ROOT, LOCAL_SKILL)):
        return None
    text = read(LOCAL_SKILL)
    front = "---" + text.split("---", 2)[1] + "---\n\n" if text.startswith("---") else ""
    return (front + read("openshape3d/Agent/ModelingGuide.md").strip() + "\n").encode("utf-8")


def mcpb():
    """A deterministic zip (fixed timestamps, sorted names) so --check can compare bytes."""
    files = {"manifest.json": read("integrations/claude-desktop/manifest.json", "rb"),
             "icon.png": read("integrations/claude-desktop/icon.png", "rb"),
             "server/index.js": read("integrations/claude-desktop/server/index.js", "rb"),
             "server/tools.json": read("openshape3d/Agent/MCPTools.json", "rb")}
    out = io.BytesIO()
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
        for name in sorted(files):
            info = zipfile.ZipInfo(name, date_time=(2026, 1, 1, 0, 0, 0))
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = 0o644 << 16
            z.writestr(info, files[name])
    return out.getvalue()


def derived():
    bundle = mcpb()
    files = {"integrations/claude-desktop/server/tools.json": read("openshape3d/Agent/MCPTools.json", "rb"),
             "openshape3d/Agent/OpenShape3D.mcpb": bundle}
    skill = local_skill()
    if skill is not None and "--check" not in sys.argv:
        files[LOCAL_SKILL] = skill
    return files


if __name__ == "__main__":
    stale = []
    for path, want in derived().items():
        full = os.path.join(ROOT, path)
        have = open(full, "rb").read() if os.path.exists(full) else None
        if have != want:
            stale.append(path)
            if "--check" not in sys.argv:
                os.makedirs(os.path.dirname(full), exist_ok=True)
                with open(full, "wb") as f:
                    f.write(want)
    skill = local_skill()
    if "--check" in sys.argv and skill is not None and read(LOCAL_SKILL, "rb") != skill:
        print("warning: " + LOCAL_SKILL + " differs from the guide — run scripts/sync_ai_resources.py",
              file=sys.stderr)
    if "--check" in sys.argv and stale:
        sys.exit("stale: " + ", ".join(stale) + " — run scripts/sync_ai_resources.py")
    print("up to date" if not stale else "rewrote " + ", ".join(stale))
