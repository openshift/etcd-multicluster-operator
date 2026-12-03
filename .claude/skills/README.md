One relative symlink per skill lives here so Claude Code discovers the
repo's skills as project skills:

- `.claude/skills/<name> -> ../../skills/<name>` for every `skills/mco-*/`
  (the operational SOP catalog);
- `.claude/skills/<name> -> ../../.agents/skills/<name>` for every
  `.agents/skills/*/` (the internal contributor skills, #65).

`make lint` (skills-gate.sh) fails on any missing, dangling or extra entry.
The wiring is documented in the repository README's "Skills" section.
