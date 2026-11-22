One relative symlink per `skills/mco-*/` lives here —
`.claude/skills/<name> -> ../../skills/<name>` — so Claude Code
discovers the repo's SOP catalog as project skills. `make lint`
(skills-gate.sh) fails on any missing or dangling entry. The wiring
is documented in the repository README's "Skills" section.
