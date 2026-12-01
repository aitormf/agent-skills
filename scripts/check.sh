#!/usr/bin/env bash
# scripts/check.sh: verificación del repositorio. Rápida y sin red.
# Van aparte, porque necesitan red: el smoke test de guardrails (scripts/test-guardrails-python.sh)
# y la suite de activación de skills (tests/evals/triggering/run.py).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

echo "▶ agentes generados al día"
scripts/build-agents.py --check

echo "▶ revisores: creer que algo no está soportado no basta para bloquear (S1)"
for n in code-reviewer finding-verifier; do
    for f in "agents/$n.md" "adapters/codex/agents/$n.toml" "adapters/opencode/agents/$n.md"; do
        grep -q "may predate it" "$f" || { echo "$f: falta la regla 'no soportado' (S1)" >&2; exit 1; }
    done
done
echo "▶ agentes de OpenCode: sin subagentes salvo con Agent, y sin mezclar el formato v1 con campos de v2"
python3 - <<'EOF'
import re, sys
from pathlib import Path
V2 = ("permissions", "request", "system", "disabled")  # con uno de estos, OpenCode 2 ignora `permission:` (probado en 2.2.0)
bad = []
for src in sorted(Path("agents").glob("*.md")):
    tools = re.search(r"^tools:(.*)$", src.read_text(encoding="utf-8"), re.M).group(1)
    fm = Path("adapters/opencode/agents", src.name).read_text(encoding="utf-8").split("\n---\n", 1)[0]
    want = "allow" if "Agent" in {t.strip() for t in tools.split(",")} else "deny"
    if f"\n  task: {want}\n" not in fm + "\n":
        bad.append(f"{src.name}: el adaptador de OpenCode debe tener 'task: {want}' (un subagente puede delegar en general, que escribe)")
    bad += [f"{src.name}: el adaptador de OpenCode mezcla 'permission:' con '{k}:'" for k in V2 if re.search(rf"^{k}:", fm, re.M)]
for b in bad:
    print(b, file=sys.stderr)
sys.exit(1 if bad else 0)
EOF

echo "▶ frontmatter de skills y agentes"
python3 - <<'EOF'
import re, sys
from pathlib import Path
bad = []
for f in sorted(Path("skills").glob("*/SKILL.md")) + sorted(Path("agents").glob("*.md")):
    m = re.match(r"---\n(.*?)\n---\n", f.read_text(encoding="utf-8"), re.S)
    fm = dict(l.split(":", 1) for l in m.group(1).splitlines() if ":" in l and not l.startswith(" ")) if m else {}
    name = fm.get("name", "").strip()
    if not name or not fm.get("description", "").strip():
        bad.append(f"{f}: falta name o description")
    elif f.name == "SKILL.md" and name != f.parent.name:
        bad.append(f"{f}: name '{name}' no coincide con el directorio")
for b in bad:
    print(b, file=sys.stderr)
sys.exit(1 if bad else 0)
EOF

echo "▶ tamaño de skills y agentes"
python3 - <<'EOF'
# Las descripciones se cargan en cada sesión y los cuerpos en cada uso: lo que crece se paga siempre.
# Subir un tope es una decisión, no un efecto secundario: se cambia aquí, en la misma PR que lo necesita.
import re, sys
from pathlib import Path
DESCRIPTION = 1024   # máximo de la especificación de Agent Skills; Claude Code y Codex rechazan más
OWN = 12_500         # caracteres de un SKILL.md o agente propio (el mayor, review-report, ronda los 12.000)
UPSTREAM = 22_000    # copiados de addyosmani/agent-skills ("Origin:" en la cabecera): su tamaño, sin crecer
bad = []
for f in sorted(Path("skills").glob("*/SKILL.md")) + sorted(Path("agents").glob("*.md")):
    text = f.read_text(encoding="utf-8")
    fm = text[4:].split("\n---\n", 1)[0]
    desc = re.search(r"^description:\s*(.*?)(?=^\S|\Z)", fm, re.S | re.M).group(1)
    if len(" ".join(desc.split())) > DESCRIPTION:
        bad.append(f"{f}: la descripción tiene {len(' '.join(desc.split()))} caracteres (máximo {DESCRIPTION})")
    cap = UPSTREAM if "\n  Origin: " in text[:2000] else OWN
    if len(text) > cap:
        bad.append(f"{f}: {len(text)} caracteres (máximo {cap}); recorta, o mueve el detalle a references/ y léelo bajo demanda")
for b in bad:
    print(b, file=sys.stderr)
sys.exit(1 if bad else 0)
EOF

echo "▶ atril: kind, nombre y relaciones de skills y agentes"
python3 - <<'EOF'
import re, sys
from pathlib import Path
SLUG = re.compile(r"[a-z0-9][a-z0-9._-]*")
def front(f):
    """Claves de primer nivel y sus listas ("  - x") del frontmatter, hasta los bloques generados de los agentes."""
    text = f.read_text(encoding="utf-8")[4:].split("\n---\n", 1)[0].split("\n# Bloques para rulesync", 1)[0]
    fm, key = {}, None
    for line in text.splitlines():
        if line.startswith("  - ") and key:
            fm[key].append(line[4:].strip())
        elif not line.startswith(" "):
            key, _, value = line.partition(":")
            fm[key] = [value.strip()] if value.strip() else []
    return fm
items = {("skill", f.parent.name): f for f in Path("skills").glob("*/SKILL.md")}
items |= {("agent", f.stem): f for f in Path("agents").glob("*.md")}
bad = []
for (kind, name), f in sorted(items.items()):
    fm = front(f)
    if fm.get("kind") != [kind]:
        bad.append(f"{f}: falta 'kind: {kind}'")
    if not SLUG.fullmatch(name):
        bad.append(f"{f}: el nombre '{name}' no es un slug de atril (minúsculas, dígitos, . _ -)")
    for rel, want in (("uses", "skill"), ("delegates", "agent"), ("related", None)):
        for item in fm.get(rel, []):
            k, _, n = item.partition(":")
            if (k, n) not in items or (want and k != want):
                bad.append(f"{f}: {rel} '{item}' no es {want or 'skill o agent'}:<nombre> de este repo")
    missing = set(fm.get("skills", [])) - {i.partition(":")[2] for i in fm.get("uses", [])}
    if kind == "agent" and missing:
        bad.append(f"{f}: las skills precargadas {sorted(missing)} deben estar en uses, para que atril route las cargue")
# Un ciclo en uses/delegates hace fallar atril route, graph y enrich para cualquier tarea (probado con atril 1.2.0).
edges = {k: [tuple(i.split(":", 1)) for r in ("uses", "delegates") for i in front(f).get(r, [])] for k, f in items.items()}
def cycle(node, path):
    if node in path:
        return path[path.index(node):] + [node]
    return next((c for n in edges.get(node, []) if (c := cycle(n, path + [node]))), None)
for k in sorted(edges):
    if c := cycle(k, []):
        bad.append("ciclo en uses/delegates: " + " -> ".join(":".join(n) for n in c))
        break
for b in bad:
    print(b, file=sys.stderr)
sys.exit(1 if bad else 0)
EOF

echo "▶ review: subagents start without the main session history (E30) and their brief stands on its own (E31) (D-0046)"
python3 - <<'PYEOF'
import re, sys
from pathlib import Path
# (skill, step heading, is a persona step: also needs the limits and the "stand on its own" sentence)
steps = [("review-prepush", "Step 3", True), ("review-prepush", "Step 4", False),
         ("review-pr", "Step 4", True), ("review-pr", "Step 6", False)]
bad = []
for skill, step, persona in steps:
    text = Path(f"skills/{skill}/SKILL.md").read_text(encoding="utf-8")
    m = re.search(rf"^## {step} .*?(?=^## |\Z)", text, re.S | re.M)
    body = m.group(0) if m else ""
    need = {  # E30: the history is not inherited; E31: the brief carries what the persona needs
        'E30 fork_turns: "none"': 'fork_turns: "none"',
        "E30 no history": "history",
        "E31 the task": "the task",
        "E31 verification results": "verification results",
    }
    if persona:
        need |= {"E31 stand on its own": "stand on its own", "E31 limits": "limits"}
    bad += [f"{skill} {step}: missing ({k})" for k, v in need.items() if v not in body]
for b in bad:
    print(b, file=sys.stderr)
sys.exit(1 if bad else 0)
PYEOF

echo "▶ review: in Codex each persona is spawned with its agent_type (E37) (R10)"
python3 - <<'PYEOF'
import re, sys
from pathlib import Path
steps = [("review-prepush", "Step 3", ["code-reviewer"]), ("review-prepush", "Step 4", ["finding-verifier"]),
         ("review-pr", "Step 4", ["code-reviewer", "security-auditor", "test-engineer"]),
         ("review-pr", "Step 6", ["finding-verifier"])]
bad = []
for skill, step, personas in steps:
    text = Path(f"skills/{skill}/SKILL.md").read_text(encoding="utf-8")
    m = re.search(rf"^## {step} .*?(?=^## |\Z)", text, re.S | re.M)
    body = m.group(0) if m else ""
    if "agent_type" not in body:
        bad.append(f"{skill} {step}: E37 missing agent_type")
    bad += [f"{skill} {step}: E37 missing persona {p}" for p in personas if p not in body]
for b in bad:
    print(b, file=sys.stderr)
sys.exit(1 if bad else 0)
PYEOF
echo "▶ review: the main session reads only what it uses (E32, E33) (R8)"
python3 - <<'PYEOF'
import re, sys
from pathlib import Path
bad = []
def skill(name):
    return Path(f"skills/{name}/SKILL.md").read_text(encoding="utf-8")
for name in ("review-prepush", "review-pr"):
    text = skill(name)
    m = re.search(r"^\*\*Read only what you use\.\*\*.*$", text, re.M)
    rule = m.group(0) if m else ""
    if not rule:
        bad.append(f"{name}: missing the 'Read only what you use.' rule")
    for k, v in {"E32 .codex/agents/": ".codex/agents/", "E32 agents/": " `agents/`", "E32 the tool loads them": "tool loads",
                 "E33 task-done only with a change folder": "task-done"}.items():
        if v not in rule:
            bad.append(f"{name}: the rule lacks ({k})")
    uses = re.search(r"^uses:\n((?:  - .*\n)+)", text, re.M).group(1)
    if "skill:task-done" in uses:
        bad.append(f"{name}: E33 uses: must not make task-done load without a change folder")
    rel = re.search(r"^related:\n((?:  - .*\n)*)", text, re.M)
    if "skill:task-done" not in (rel.group(1) if rel else ""):
        bad.append(f"{name}: E33 related: must declare skill:task-done (the audit script)")
pr = skill("review-pr")
if "review-prepush" not in (re.search(r"^\*\*Read only what you use\.\*\*.*$", pr, re.M) or re.match("", "")).group(0):
    bad.append("review-pr: E33 the rule does not name review-prepush")
if "skill:review-prepush" in pr.split("\n---\n", 1)[0]:
    bad.append("review-pr: E33 uses: must not load review-prepush")
step3 = re.search(r"^## Step 3 .*?(?=^## |\Z)", pr, re.S | re.M).group(0)
if "review-prepush" in step3:
    bad.append("review-pr Step 3: E33 must not send the reader to review-prepush")
for k, v in {"the command": "task_done.py --audit docs/changes/<change>", "task-done-dir": "<task-done-dir>",
             "exit 3": "exit 3", "not checked": "Test protection: not checked"}.items():
    if v not in step3:
        bad.append(f"review-pr Step 3: E33 the audit lacks ({k})")
for b in bad:
    print(b, file=sys.stderr)
sys.exit(1 if bad else 0)
PYEOF

echo "▶ test criterion: same text in implement and review-report"
python3 - <<'EOF'
import sys
from pathlib import Path
key = "**When a change needs a test.**"
copies = {f: [l for l in Path(f).read_text(encoding="utf-8").splitlines() if l.startswith(key)]
          for f in ("agents/implement.md", "skills/review-report/SKILL.md")}
texts = {tuple(c) for c in copies.values()}
if any(len(c) != 1 for c in copies.values()) or len(texts) != 1:
    print(f"the paragraph '{key}' must appear once, identical, in {', '.join(copies)}", file=sys.stderr)
    sys.exit(1)
EOF

echo "▶ tareas por objetivo E1-E5 E8 E9: los cuatro textos dicen lo mismo (D-0058, D-0059)"
python3 - <<'EOF'
import re, sys
from pathlib import Path
T = {f: Path(f).read_text(encoding="utf-8") for f in (
    "skills/idea-to-change/SKILL.md", "skills/plan-to-tasks/SKILL.md",
    "agents/implement.md", "agents/code-reviewer.md")}
splitters = ("skills/idea-to-change/SKILL.md", "skills/plan-to-tasks/SKILL.md")
bad = []
def need(ok, msg):
    if not ok:
        bad.append(msg)
for f, t in T.items():
    need("D-0033" not in t and "150 lines" not in t, f"{f}: old limits")
    need(not re.search(r"200 (changed )?lines|beyond 200|more than 200", t), f"{f}: still says 200 lines")
    need("give the count" not in t and "git diff --shortstat" not in t, f"{f}: still counts the size")
for f in splitters:  # E1, E3, E5
    t = T[f]
    need("D-0058" in t and "one goal" in t.lower(), f"E1 {f}: the goal criterion")
    need("endpoint" in t and "table" in t, f"E1 {f}: the endpoint / table example")
    need('without "and"' in t and "two tasks" in t, f"E3 {f}: two goals, two tasks")
    need("no line limit" in t, f"E1 {f}: no line limit")
    need("GET /invoices" in t and "two rules" in t, f"E2 {f}: several rules, one goal")
    need("D-0044" in t and "feature flag" in t, f"E5 {f}: the flag stays")
i = T["agents/implement.md"]  # E4
need("D-0059" in i and "never stop or report because of the size" in i, "E4 implement")
need("D-0044" in i and "feature flag" in i and "second purpose" in i, "E4 implement: flag and second purpose stay")
c = T["agents/code-reviewer.md"]  # E8, E9
need("D-0059" in c and "never report the size alone" in c, "E8 code-reviewer")
need("diff_size.py" not in c, "E8 code-reviewer: counts the size")
need("Optional" in c and "mixes goals" in c and "name the files of each" in c, "E9 code-reviewer")
if bad:
    print("tasks by goal (D-0058, D-0059) not said in: " + "; ".join(bad), file=sys.stderr)
    sys.exit(1)
EOF
echo "▶ task-done"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
td=skills/task-done/scripts/task_done.py
fail() { echo "task-done: $1" >&2; cat "$tmp/out" >&2; exit 1; }
task() {  # task <change folder> <id> <examples> [status] [depends_on] [verification]: writes <folder>/tasks/<id>-t.md
  mkdir -p "$1/tasks"
  printf -- '---\nid: %s\ntitle: task %s\nstatus: %s   # todo | doing | done\ndepends_on: [%s]\nexamples: [%s]\nverification: %s\n---\nPurpose.\n' \
    "$2" "$2" "${4:-todo}" "${5:-}" "$3" "${6:-true}" > "$1/tasks/$2-t.md"
}
status_is() { grep -q "^status: $2 " "$1"; }  # status_is <task file> <status>
: > "$tmp/out"
f="$tmp/plain"; task "$f" T1 "" todo "" 'python3 --version'; task "$f" T2 "" todo "" false; task "$f" T3 "" todo "" 'python3 --version'
printf -- '---\nstatus: open\n---\n' > "$f/README.md"
python3 "$td" "$f" T1 -- python3 --version 2>"$tmp/err" >/dev/null
grep -q warning "$tmp/err" && fail "warned with the declared command"
python3 "$td" "$f" T2 -- false >/dev/null && fail "marked a failing task"
python3 "$td" "$f/tasks/T3-t.md" -- true 2>"$tmp/err" >/dev/null || fail "did not take the task from its file"
grep -q warning "$tmp/err" || fail "did not warn about a command that is not the declared one"
python3 "$td" "$f" T9 -- true >"$tmp/out" 2>&1 && fail "accepted a task that does not exist"
grep -q "T9-\*\.md" "$tmp/out" || fail "did not name the task file searched"
status_is "$f/tasks/T1-t.md" done && status_is "$f/tasks/T2-t.md" todo && status_is "$f/tasks/T3-t.md" done \
  && grep -q '^status: open$' "$f/README.md" || fail "did not leave the task files and the README as expected"
grep -q '^status: done   # todo | doing | done$' "$f/tasks/T1-t.md" || fail "dropped the comment of the status line"
sed -i 's/^status: todo /status: wip /' "$f/tasks/T2-t.md"
python3 "$td" "$f" T2 -- true >"$tmp/out" 2>&1 && fail "accepted a task file with a malformed frontmatter"
grep -q "status 'wip'" "$tmp/out" || fail "did not say what is malformed in the task file"

echo "▶ task-done: in a git worktree, with GIT_DIR exported by the hook, the dependencies done in the base are seen (#96)"
here=$PWD; wr=$(mktemp -d); wg() { git -C "$wr/r" "$@"; }
git init -q -b main "$wr/r"; wg config user.email t@t; wg config user.name t
mkdir -p "$wr/r/docs/changes/96-wt/tasks"
printf -- '---\nstatus: open\nissue: null\n---\n\n# wt\n\n## Mapa de ejemplos\n\n```\nRule R1: r\n```\n' > "$wr/r/docs/changes/96-wt/README.md"
printf -- '---\nid: T1\ntitle: t1\nstatus: done\ndepends_on: []\nexamples: []\nverification: "true"\n---\n' > "$wr/r/docs/changes/96-wt/tasks/T1-a.md"
printf -- '---\nid: T2\ntitle: t2\nstatus: todo\ndepends_on: [T1]\nexamples: []\nverification: "true"\n---\n' > "$wr/r/docs/changes/96-wt/tasks/T2-b.md"
wg add -A; wg commit -qm init; wg branch -q 96-wt/T2
wg worktree add -q "$wr/wt" 96-wt/T2
wt_git_dir=$(git -C "$wr/wt" rev-parse --absolute-git-dir)
(cd "$wr/wt" && GIT_DIR="$wt_git_dir" python3 "$here/$td" --audit docs/changes/96-wt T2) > "$wr/out" 2>&1 || true
! grep -q "not done in" "$wr/out" && grep -q "^T2 " "$wr/out" || { cat "$wr/out"; fail "--audit in a worktree with GIT_DIR set took the dependency T1 for not done (#96)"; }
rm -rf "$wr"

echo "▶ task-done: red commit protection (commits of the branch since the base branch)"
r="$tmp/repo"; mkdir -p "$r/tests" "$r/src"; git -C "$r" init -q -b main
ch="$r/docs/changes/a"
g() { git -C "$r" -c user.name=t -c user.email=t@t "$@"; }
done_() { rc=0; python3 "$td" "$ch" "$1" -- true >"$tmp/out" 2>&1 || rc=$?; return $rc; }
marked() { status_is "$ch/tasks/$1-t.md" done; }
printf 'def test_E1_old(): assert f() == 0\n' > "$r/tests/test_old.py"; g add -A; g commit -qm "test(T1): E1 red, an older change"
g checkout -qb feat/1-a
mkdir -p "$ch"; { printf -- '---\nstatus: open\n---\n\n## Example map\n\n'; for i in $(seq 1 20); do echo "  E$i: e$i"; done; } > "$ch/README.md"
task "$ch" T1 "E1, E2"; task "$ch" T2 E3; task "$ch" T3 E4; task "$ch" T4 E5; task "$ch" T5 E6; task "$ch" T6 E7; task "$ch" T7 E8 done
g add -A; g commit -qm "docs: tasks"
done_ T1 || true; [ $rc = 3 ] && ! marked T1 && grep -q "since main" "$tmp/out" || fail "counted a red commit from the base branch"
printf 'def test_E1_a(): assert f() == 1\ndef test_E2_b(): assert f() == 2\n' > "$r/tests/test_a.py"
g add tests; g commit -qm "test(T1): E1 E2 red"
echo 'def f(): return 1' > "$r/src/a.py"; g add src; g commit -qm "feat(T1): a"
done_ T1 && marked T1 || fail "rejected a protected red commit"
printf 'def test_E3_c(): assert f() == 3\n' >> "$r/tests/test_a.py"; g add tests; g commit -qm "test(T2): E3 red"
done_ T1 || fail "a red commit of another task that only adds tests broke T1's protection"
sed -i 's/== 3/== 1/' "$r/tests/test_a.py"
done_ T2 || true; [ $rc = 3 ] && ! marked T2 || fail "accepted an uncommitted change to a red test"
g commit -qm "feat(T2): c" -- tests
done_ T2 || true; [ $rc = 3 ] || fail "accepted a commit that changes a red test"
printf 'def test_E9_d(): pass\n' > "$r/tests/test_d.py"; g add tests; g commit -qm "test(T3): E9 red"
done_ T3 || true; [ $rc = 3 ] && grep -q "E4 has no test" "$tmp/out" || fail "accepted a red commit without the task's example"
printf 'def test_E5_e(): pass\n' > "$r/tests/test_e.py"; g add tests; g commit -qm "test(T4): E5 red"
printf 'def test_E5_e(): pass\ndef test_e_edge(): pass\n' > "$r/tests/test_e.py"; g commit -qm "feat(T4): e" -- tests
done_ T4 && marked T4 || fail "rejected new tests added after the red commit"
printf 'def test_E6_f(): assert f() == 6\n' > "$r/tests/test_f.py"; g add tests; g commit -qm "test(T5): E6 red"
printf 'def test_E6_f(): assert True\ndef test_E7_g(): assert f() == 7\n' > "$r/tests/test_f.py"; g commit -qm "test(T6): E7 red" -- tests
done_ T5 || true; [ $rc = 3 ] && ! marked T5 && grep -q "test(T6)" "$tmp/out" || fail "accepted a red test changed by the red commit of another task"
task "$ch" T8 E1; task "$ch" T9 E11; task "$ch" T10 E12
printf 'def test_E10_h(): pass\n' > "$r/tests/test_h.py"; g add tests; g commit -qm "test(T8): E10 red"
done_ T8 || true; [ $rc = 3 ] && grep -q "E1 has no test" "$tmp/out" || fail "took a test of E10 for a test of E1"
printf 'def test_E11_i(): assert f() == 11\n' > "$r/tests/test_i.py"; g add tests; g commit -qm "test(T9): E11 red"
printf 'def test_E11_i(): assert True\n' > "$r/tests/test_i.py"; g commit -qm "test(T9): E11 again" -- tests
done_ T9 || true; [ $rc = 3 ] && grep -q "removes or changes" "$tmp/out" || fail "accepted a second red commit of the task that changes the first one's test"
printf 'def test_E12_j(): pass\n' >> "$r/tests/test_old.py"; g add tests; g commit -qm "test(T10): E12 red"
sed -i 's/== 0/== 10/' "$r/tests/test_old.py"; g commit -qm "feat(T10): j" -- tests
done_ T10 && marked T10 || fail "rejected a change to a line the red commit did not add, in a file it touched"
task "$ch" T11 E13; task "$ch" T12 E14; task "$ch" T13 E15; task "$ch" T14 E16; task "$ch" T15 E17; task "$ch" T16 E18
printf "it('old', () => {\n  expect(g()).toBe(0);\n});\n" > "$r/tests/k.test.js"; g add tests; g commit -qm "test: an older test"
printf "it('E13 k', () => {\n  expect(k()).toBe(13);\n});\n" >> "$r/tests/k.test.js"; g add tests; g commit -qm "test(T11): E13 red"
printf "it('E13 k', () => {\n  expect(k()).toBe(13);\n});\n" > "$r/tests/k.test.js"; g commit -qm "feat(T11): drop the old test" -- tests
done_ T11 && marked T11 || fail "took a removed line with the same text as a red one for the red one"
printf 'def test_E14_l(): assert f() == 14\n' > "$r/tests/test_canción.py"; g add tests; g commit -qm "test(T12): E14 red"
printf 'def test_E14_l(): assert True\n' > "$r/tests/test_canción.py"; g commit -qm "feat(T12): l" -- tests
done_ T12 || true; [ $rc = 3 ] && grep -q "test_canción.py" "$tmp/out" || fail "accepted a changed red test whose path is not ASCII"
g rev-parse HEAD > "$tmp/ignore-revs"; g config blame.ignoreRevsFile "$tmp/ignore-revs"  # the change hidden from git blame
done_ T12 || true; g config --unset blame.ignoreRevsFile; [ $rc = 3 ] || fail "a blame.ignoreRevsFile hid a change to a red test"
printf 'X = 0\n' > "$r/tests/test_m.py"; g add tests; g commit -qm "test: m fixture"
printf 'def test_E15_m(): assert f() == 15\n' >> "$r/tests/test_m.py"; g add tests; g commit -qm "test(T13): E15 red"
g checkout -qb side; sed -i 's/X = 0/X = 1/' "$r/tests/test_m.py"; g commit -qm "feat(T13): m on a side branch" -- tests
g checkout -q feat/1-a; sed -i 's/X = 0/X = 2/' "$r/tests/test_m.py"; g commit -qm "feat(T13): m" -- tests
g merge -q side >/dev/null 2>&1 || true  # conflict on X; the resolution also weakens the red test (an evil merge)
printf 'X = 3\ndef test_E15_m(): assert f() == 99\n' > "$r/tests/test_m.py"; g add tests; g commit -qm "merge side into feat/1-a"
done_ T13 || true; [ $rc = 3 ] && grep -q "'merge side into feat/1-a' removes or changes" "$tmp/out" || fail "accepted a merge commit that changes a red test"
printf 'def test_E16_n(): assert f() == 16\n' > "$r/tests/test_n.py"; g add tests; g commit -qm "test(T14): E16 red"
g mv tests/test_n.py tests/test_n2.py; g commit -qm "refactor(T14): rename the test file"
done_ T14 && marked T14 || fail "a rename of the whole red test file broke its protection"
sed -i 's/== 16/== 0/' "$r/tests/test_n2.py"; g commit -qm "feat(T14): n" -- tests
done_ T14 || true; [ $rc = 3 ] && grep -q "test_n2.py" "$tmp/out" || fail "lost the protection of a red test after its file was renamed"
printf 'def test_XE17_o(): pass\n' > "$r/tests/test_o.py"; g add tests; g commit -qm "test(T15): E17 red"
done_ T15 || true; [ $rc = 3 ] && grep -q "E17 has no test" "$tmp/out" || fail "took a test of XE17 for a test of E17"
printf 'def test_E18_p(): pass\n\ndef test_E18_q(): pass\n' > "$r/tests/test_p.py"; g add tests; g commit -qm "test(T16): E18 red"
printf 'def test_E18_p(): pass\ndef test_E18_q(): pass\n' > "$r/tests/test_p.py"; g commit -qm "style(T16): drop a blank line" -- tests
done_ T16 && marked T16 || fail "a blank line the red commit added was protected"
task "$ch" T17 E19
printf 'def test_E19_q(): assert f() == 19\n' > "$r/tests/test_q.py"; g add docs tests; g commit -qm "test(T17): E19 red"
printf 'def test_E19_q(): pass\n' > "$r/tests/test_q.py"; sed -i 's/^examples: \[E19\]$/examples: []/' "$ch/tasks/T17-t.md"
g add docs tests; g commit -qm "feat(T17): q, and E19 dropped from the task file"
done_ T17 || true; [ $rc = 3 ] && ! marked T17 && grep -q "no longer declares E19" "$tmp/out" || fail "dropping the examples from the task file turned off the protection of the red commit"
python3 "$td" --audit "$ch" T17 >"$tmp/out" 2>&1 || true
grep -q "^T17 (todo): PROBLEM: the task file of T17 no longer declares E19" "$tmp/out" || fail "--audit missed a task whose examples were dropped after its red commit"
if command -v ssh-keygen >/dev/null; then  # signed commits with log.showSignature=true
  ssh-keygen -q -t ed25519 -N '' -f "$tmp/sign" >/dev/null
  task "$ch" T18 E20
  printf 'def test_E20_r(): assert f() == 20\n' > "$r/tests/test_r.py"; g add docs tests
  g -c gpg.format=ssh -c user.signingkey="$tmp/sign" commit -S -qm "test(T18): E20 red"
  g config log.showSignature true
  done_ T18 || true; g config --unset log.showSignature; [ $rc = 0 ] && marked T18 || fail "log.showSignature=true with signed commits broke the history parsing"
fi

echo "▶ task-done --audit of a task (read-only, for the review)"
audit() { rc=0; python3 "$td" --audit "$@" >"$tmp/out" 2>&1 || rc=$?; return $rc; }
cp -r "$ch" "$tmp/before"
audit "$ch" T4; [ $rc = 0 ] && grep -q "^T4 (done): ok" "$tmp/out" || fail "--audit did not accept a protected task"
audit "$ch" T2 || true; [ $rc = 3 ] && grep -q "^T2 (todo): PROBLEM: commit .* removes or changes" "$tmp/out" || fail "--audit missed a red test changed later"
audit "$ch" T5 || true; grep -q "^T5 (todo): PROBLEM: commit .* 'test(T6)" "$tmp/out" || fail "--audit missed a red test changed by another task's red commit"
audit "$ch" T3 || true; grep -q "^T3 (todo): PROBLEM: E4 has no test" "$tmp/out" || fail "--audit missed an example without a test"
audit "$ch" T7 || true; grep -q "^T7 (done): PROBLEM: no red commit" "$tmp/out" || fail "--audit missed a done task without a red commit"
diff -r "$ch" "$tmp/before" >/dev/null || fail "--audit edited the change folder"
printf 'def test_E5_e(): assert False\n' > "$r/tests/test_e.py"
audit "$ch" T4 || true; grep -q "^T4 (done): ok" "$tmp/out" || fail "--audit counted uncommitted changes"
git -C "$r" checkout -q -- tests/test_e.py

echo "▶ task-done: the change and the task of the branch, <change>/T<n>"
tda="$PWD/$td"; c="$tmp/change"; mkdir -p "$c/tests" "$c/src"; git -C "$c" init -q -b main
gc() { git -C "$c" -c user.name=t -c user.email=t@t "$@"; }
tdc() { rc=0; (cd "$c/tests" && python3 "$tda" "$@") >"$tmp/out" 2>&1 || rc=$?; return $rc; }
printf 'def test_E1_old(): pass\n' > "$c/tests/test_old.py"; gc add -A; gc commit -qm "test(T1): E1 red, an older change"
cc="$c/docs/changes/7-cancel"; mkdir -p "$cc"
printf -- '---\nstatus: open\nissue: 7\n---\n\n## Example map\n\n  E1: a\n  E2: b\n' > "$cc/README.md"
printf -- '---\nstatus: approved   # draft | approved | obsolete\n---\n' | tee "$cc/spec.md" > "$cc/plan.md"
task "$cc" T1 E1; task "$cc" T2 E2 todo T1
gc add docs; gc commit -qm "docs: plan of 7-cancel"  # the plan PR, merged
gc checkout -qb 7-cancel/plan
tdc -- true || true; [ $rc = 2 ] && grep -q "plan branch" "$tmp/out" || fail "marked a task on the plan branch"
gc checkout -qb 7-cancel/T9 main
tdc -- true || true; [ $rc = 2 ] && grep -q "7-cancel/tasks/T9-\*\.md" "$tmp/out" || fail "did not exit 2 naming the task file searched for a task that does not exist"
gc checkout -qb 8-other/T1 main
tdc -- true || true; [ $rc = 2 ] && grep -q "docs/changes/8-other" "$tmp/out" || fail "did not exit 2 naming the folder searched for a branch without a change folder"
tdc --audit || true; [ $rc = 2 ] || fail "--audit did not exit 2 for a branch without a change folder"
gc checkout -qb 7-cancel/T1 main
tdc -- true || true; [ $rc = 3 ] || fail "counted a red commit from the base branch for the task of the branch"
printf 'def test_E1_a(): pass\n' > "$c/tests/test_a.py"; gc add tests; gc commit -qm "test(T1): E1 red"
echo 'x = 1' > "$c/src/a.py"; gc add src; gc commit -qm "feat(T1): a"
tdc -- true && status_is "$cc/tasks/T1-t.md" done && status_is "$cc/tasks/T2-t.md" todo || fail "did not mark the task of the branch"
grep -q '^status: open$' "$cc/README.md" || fail "set status: done in the README with tasks left"
grep -q '^status: approved ' "$cc/spec.md" || fail "set the spec obsolete with tasks left"
tdc --audit && grep -q "^T1 (done): ok" "$tmp/out" || fail "--audit did not check the task of the branch"
gc commit -qam "feat(T1): done"
gc checkout -qb feat/7-cancel/T2 main  # branched before T1 is merged: its T1 is still todo
tdc --audit || true; [ $rc = 3 ] && grep -q "^T2 (todo): pending" "$tmp/out" \
  && grep -q "^T2 (todo): PROBLEM: depends on T1, not done in main" "$tmp/out" || fail "--audit missed a dependency not done in the base branch"
sed -i 's/^examples: \[E2\]$/examples: [E2, E5]/' "$cc/tasks/T2-t.md"
tdc --audit || true; grep -q "^T2 (todo): PROBLEM: E5 not in the example map" "$tmp/out" || fail "--audit missed an example of the task that is not in the map"
gc checkout -q -- docs
gc checkout -q main; gc merge -q --ff-only 7-cancel/T1; gc checkout -q feat/7-cancel/T2
tdc --audit && ! grep -q PROBLEM "$tmp/out" || fail "--audit did not take T1 as done once merged into the base branch"
printf 'def test_E2_b(): pass\n' > "$c/tests/test_b.py"; gc add tests; gc commit -qm "test(T2): E2 red"
mkdir -p "$c/src"; echo 'y = 2' > "$c/src/b.py"; gc add src; gc commit -qm "feat(T2): b"
tdc -- true && status_is "$cc/tasks/T2-t.md" done || fail "did not mark T2"
grep -q '^status: done$' "$cc/README.md" && grep -q '^issue: 7$' "$cc/README.md" || fail "did not set status: done in the README when the last task was done (T1 done in the base branch)"
grep -q '^status: obsolete   # draft' "$cc/spec.md" && grep -q '^status: obsolete ' "$cc/plan.md" || fail "did not set spec.md and plan.md obsolete when the change was done (D-0006)"
gc commit -qam "feat(T2): done"; gc checkout -q main; gc merge -q --no-edit feat/7-cancel/T2
gc checkout -qb fix/7-cancel/T1  # same name as a change already finished in main
tdc -- true || true; [ $rc = 2 ] && grep -q "finished change" "$tmp/out" || fail "reused the folder of a finished change"
tdc --audit || true; [ $rc = 2 ] && grep -q "finished change" "$tmp/out" || fail "--audit reused the folder of a finished change"
gc checkout -q main; zc="$c/docs/changes/11-z"; mkdir -p "$zc"
printf -- '---\nstatus: open\n---\n\nstatus: done (only the frontmatter counts)\n' > "$zc/README.md"; task "$zc" T1 ""
gc add docs; gc commit -qm "docs: 11-z, open"; gc checkout -qb 11-z/T1
tdc -- true && status_is "$zc/tasks/T1-t.md" done || fail "took 'status: done' outside the frontmatter for a finished change"
n="$tmp/nobase"; mkdir -p "$n"; git -C "$n" init -q -b trunk
git -C "$n" -c user.name=t -c user.email=t@t commit -q --allow-empty -m "chore: start"
task "$n/ch" T1 E1
rc=0; python3 "$td" "$n/ch" T1 -- true >"$tmp/out" 2>&1 || rc=$?
[ $rc = 3 ] && grep -q "PROBLEM: .*no base branch" "$tmp/out" || fail "did not exit 3 with a PROBLEM line without a base branch"
audit "$n/ch" T1 || true; [ $rc = 3 ] && grep -q "^PROBLEM: .*no base branch" "$tmp/out" || fail "--audit did not exit 3 with a PROBLEM line without a base branch"
w="$tmp/work"; mkdir -p "$w/tests"; git init -q --bare -b main "$tmp/origin.git"; git -C "$w" init -q -b main
gw() { git -C "$w" -c user.name=t -c user.email=t@t "$@"; }
gw commit -q --allow-empty -m "chore: start"; gw remote add origin "$tmp/origin.git"; gw push -q origin main main:develop
gw checkout -qb feat/9-x origin/develop; task "$w/ch" T1 E1; gw add -A; gw commit -qm "docs: tasks"
gw remote set-head origin develop
audit "$w/ch" T1 || true; grep -q "since origin/develop" "$tmp/out" || fail "--audit did not take origin/HEAD as the base branch"
gw checkout -qb old main; printf 'def test_E1_old(): pass\n' > "$w/tests/test_old.py"; gw add tests; gw commit -qm "test(T1): E1 red, merged earlier"
gw push -q origin old:main; gw checkout -qb feat/10-y origin/main  # the local main is stale: it lacks that commit
task "$w/ch" T1 E1 done; gw add -A; gw commit -qm "docs: tasks"
gw remote set-head origin -d
audit "$w/ch" T1 || true; grep -q "since origin/main" "$tmp/out" && grep -q "^T1 (done): PROBLEM: no red commit" "$tmp/out" || fail "--audit took a stale local main over origin/main"

echo "▶ task-done: board (D-0030) and --audit of the plan (D-0032)"
bd=skills/task-done/scripts/board.py
b="$tmp/board"; bc="$b/docs/changes/9-board"; mkdir -p "$bc"; git -C "$b" init -q -b main
gb() { git -C "$b" -c user.name=t -c user.email=t@t "$@"; }
board() { rc=0; python3 "$bd" "$@" >"$tmp/out" 2>&1 || rc=$?; return $rc; }
printf -- '---\nstatus: open\n---\n\n## Example map\n\n  E1: a\n  E2: b\n  E3: c\n  E4: d\n' > "$bc/README.md"
task "$bc" T1 E1 done; task "$bc" T2 E2 todo T1; task "$bc" T3 E3 todo T2; task "$bc" T4 E4; task "$bc" T5 "" todo "T1, T6"; task "$bc" T6 ""
gb add -A; gb commit -qm "docs: plan of 9-board"; gb branch 9-board/T4
task "$bc" T6 "" done  # done here, not merged
board "$bc"; [ $rc = 0 ] || fail "the board failed on a valid change"
grep -q "^T1 done: task T1$" "$tmp/out" && grep -q "^T2 ready: task T2$" "$tmp/out" && grep -q "^T3 blocked by T2: task T3$" "$tmp/out" \
  || fail "the board did not list done, ready and blocked tasks"
grep -q "^T4 doing (branch 9-board/T4): task T4$" "$tmp/out" || fail "the board did not take a task with a branch as doing"
grep -q "^T6 doing: task T6$" "$tmp/out" && grep -q "^T5 blocked by T6: task T5$" "$tmp/out" || fail "the board took a task done but not merged as done"
board --json "$bc"; [ $rc = 0 ] || fail "board --json failed on a valid change"
python3 - "$tmp/out" <<'PY' || fail "board --json did not give the tasks, their state and the base branch (D-0049)"
import json, sys
d = json.load(open(sys.argv[1]))
t = {x["id"]: x for x in d["tasks"]}
kinds = {k: v["kind"] for k, v in t.items()}
assert d["base"] == "main", d["base"]
assert kinds == {"T1": "done", "T2": "ready", "T3": "blocked", "T4": "doing", "T5": "blocked", "T6": "doing"}, kinds
assert t["T4"]["branch"] == "9-board/T4" and t["T2"]["branch"] is None
assert t["T2"]["depends_on"] == ["T1"] and t["T2"]["examples"] == ["E2"] and t["T2"]["title"] == "task T2"
assert t["T1"]["path"].endswith("tasks/T1-t.md"), t["T1"]["path"]
PY
board "$bc" --json; [ $rc = 0 ] && grep -q '"tasks"' "$tmp/out" || fail "board.py did not accept --json after the folder"
boardj() { rc=0; python3 "$bd" --json "$@" >"$tmp/out" 2>"$tmp/err" || rc=$?; return $rc; }
boardj "$bc"; [ $rc = 0 ] && [ ! -s "$tmp/err" ] && python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$tmp/out" \
  || fail "board --json did not print the JSON on stdout alone (D-0049)"
rc=0; (cd "$b/docs" && python3 "$OLDPWD/$bd" changes/9-board --json) >"$tmp/out" 2>"$tmp/err" || rc=$?
[ $rc = 0 ] && python3 -c 'import json,sys; p = json.load(open(sys.argv[1]))["tasks"][0]["path"]; assert p == "docs/changes/9-board/tasks/T1-t.md", p' "$tmp/out" \
  || fail "board --json from a subfolder did not give the path from the repo root"
cl="$tmp/board-clone"; git clone -q "$b" "$cl"
boardj "$cl/docs/changes/9-board"; [ $rc = 0 ] && python3 -c 'import json,sys; d = json.load(open(sys.argv[1])); assert d["base"] == "origin/main", d["base"]' "$tmp/out" \
  || fail "board --json did not give the base ref (origin/main) in a clone with a remote"
gb checkout -q -- docs; gb checkout -qb 9-board/plan
rc=0; (cd "$b" && python3 "$tda" --audit) >"$tmp/out" 2>&1 || rc=$?
[ $rc = 0 ] && grep -q "audit of the plan" "$tmp/out" || fail "--audit of the plan branch failed on a valid plan"
(cd "$b/docs" && python3 "${tda%/*}/board.py") >"$tmp/out" 2>&1 && grep -q "^T2 ready" "$tmp/out" || fail "the board did not take the change from the branch"
task "$bc" T2 E2 todo T9
board "$bc" || true; [ $rc = 2 ] && grep -q "T2 depends on T9, which does not exist" "$tmp/out" || fail "the board did not exit 2 on a dependency that does not exist"
board --json "$bc" || true; [ $rc = 2 ] && grep -q "T2 depends on T9, which does not exist" "$tmp/out" && ! grep -q "^{" "$tmp/out" || fail "board --json did not exit 2 with the problems and no JSON"
boardj "$bc" || true; [ $rc = 2 ] && [ ! -s "$tmp/out" ] && grep -q "T2 depends on T9, which does not exist" "$tmp/err" || fail "board --json did not exit 2 with the problems on stderr and nothing on stdout"
(cd "$b" && python3 "$tda" --audit) >"$tmp/out" 2>&1 && fail "--audit of the plan branch accepted a dependency that does not exist"
grep -q "^PROBLEM: T2 depends on T9" "$tmp/out" || fail "--audit of the plan missed a dependency that does not exist"
task "$bc" T2 E2 todo T3
board "$bc" || true; [ $rc = 2 ] && grep -q "cycle: T2 -> T3 -> T2" "$tmp/out" || fail "the board did not exit 2 on a cycle"
audit "$bc" || true; [ $rc = 3 ] && grep -q "^PROBLEM: cycle: T2 -> T3 -> T2" "$tmp/out" || fail "--audit of the plan missed a cycle"
task "$bc" T2 E2 wip T1
board "$bc" || true; [ $rc = 2 ] && grep -q "status 'wip'" "$tmp/out" || fail "the board did not exit 2 on a malformed frontmatter"
audit "$bc" || true; [ $rc = 3 ] && grep -q "^PROBLEM: T2-t.md: status 'wip'" "$tmp/out" || fail "--audit of the plan missed a malformed frontmatter"
gb checkout -q -- docs; printf '  E9: an example of the map in no task\n' >> "$bc/README.md"
audit "$bc" || true; [ $rc = 3 ] && grep -q "^PROBLEM: E9 is in the example map but in no task's examples" "$tmp/out" || fail "--audit of the plan missed a map example in no task"

echo "▶ review: no GitHub credentials in the pre-push hook nor in the review job; gh denied as defence in depth (D-0021, D-0027)"
mkdir -p "$tmp/bin"
cat > "$tmp/bin/claude" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$CLAUDE_ARGS"
{ echo "tokens=${GH_TOKEN-}${GITHUB_TOKEN-}${GH_ENTERPRISE_TOKEN-}${GITHUB_ENTERPRISE_TOKEN-}"; echo "$GH_CONFIG_DIR"; ls -A "$GH_CONFIG_DIR"; } > "$CLAUDE_ENV"
echo "REVIEW_RESULT: PASS critical=0 required=0 uncertain=0"
FAKE
chmod +x "$tmp/bin/claude"
hook="$PWD/skills/review-prepush/scripts/harness-review.sh"
(cd "$r" && echo "refs/heads/x $(git rev-parse HEAD) refs/heads/x 0000000000000000000000000000000000000000" \
  | env -u CLAUDECODE -u OPENCODE CODEX_THREAD_ID=t GH_TOKEN=t GITHUB_TOKEN=t GH_ENTERPRISE_TOKEN=t GITHUB_ENTERPRISE_TOKEN=t REVIEW_KIT_FAIL_CLOSED=1 CLAUDE_ARGS="$tmp/args" CLAUDE_ENV="$tmp/env" PATH="$tmp/bin:$PATH" bash "$hook") >/dev/null 2>&1 || { echo "the pre-push hook failed with a passing review" >&2; exit 1; }
grep -A1 -x -- --disallowedTools "$tmp/args" | grep -q 'Bash(gh:\*)' || { echo "the pre-push hook does not deny Bash(gh:*)" >&2; exit 1; }
# The real control: claude runs with no token variables and an empty gh config directory, removed afterwards.
gh_dir=$(sed -n 2p "$tmp/env")
[ "$(sed -n 1p "$tmp/env")" = "tokens=" ] && [ -n "$gh_dir" ] && [ "$(wc -l < "$tmp/env")" -eq 2 ] && [ ! -e "$gh_dir" ] \
  || { echo "the pre-push hook gives claude GitHub credentials (a token, or a gh config directory that is not empty and temporary)" >&2; cat "$tmp/env" >&2; exit 1; }
echo "▶ review: the pre-push hook reuses the verdict of a diff it already reviewed (#7)"
v="$tmp/verdict"; mkdir -p "$v/bin"; git -C "$v" init -q -b main
gv() { git -C "$v" -c user.name=t -c user.email=t@t "$@"; }
echo a > "$v/f"; gv add f; gv commit -qm base; gv checkout -qb feat; echo b >> "$v/f"; gv commit -qam change
cat > "$v/bin/claude" <<'FAKE'
#!/usr/bin/env bash
echo run >> "$CLAUDE_CALLS"; printf '%s\n' "$@" > "$CLAUDE_CALLS.args"
[ "$FAKE_RESULT" = fail ] && exit 1
echo "REVIEW_RESULT: $FAKE_RESULT critical=0 required=0 uncertain=0"
FAKE
chmod +x "$v/bin/claude"; ln -s claude "$v/bin/codex"  # claude authors are reviewed by codex now (D-0056): the same fake
marks=(CLAUDECODE=1)  # the agent markers of the push: the tests set them, never the real environment of whoever runs this (D-0056)
push() {  # push <PASS|BLOCK|fail> [env…]: runs the hook; sets rc and calls (how many times claude ran)
  local result=$1; shift; rm -f "$v/calls" "$v/calls.args"
  (cd "$v" && echo "refs/heads/feat $(git rev-parse HEAD) refs/heads/feat 0000000000000000000000000000000000000000" \
    | env -u CLAUDECODE -u CODEX_THREAD_ID -u OPENCODE ${marks[@]+"${marks[@]}"} "$@" FAKE_RESULT="$result" CLAUDE_CALLS="$v/calls" PATH="$v/bin:$PATH" bash "$hook") >"$v/out" 2>&1 && rc=0 || rc=$?
  calls=$(cat "$v/calls" 2>/dev/null || true); calls=$(printf %s "$calls" | grep -c run || true)
}
vfail() { echo "pre-push verdict cache: $1" >&2; cat "$v/out" >&2; exit 1; }
push PASS;  [ $rc = 0 ] && [ "$calls" = 1 ] || vfail "the first push did not run the review"
grep -Eq "^[0-9a-f]{64} PASS main [0-9TZ:-]+ [a-z]+$" "$v/.git/review-kit/verdicts" || vfail "the verdict was not saved with its hash, base and date"
push BLOCK; [ $rc = 0 ] && [ "$calls" = 0 ] || vfail "a second push of the same diff ran the review again"
push BLOCK REVIEW_KIT_RERUN=1; [ $rc = 1 ] && [ "$calls" = 1 ] || vfail "REVIEW_KIT_RERUN=1 did not review again"
push PASS;  [ $rc = 1 ] && [ "$calls" = 0 ] || vfail "a blocked diff was let through without a review"
grep -q "report: .*/[0-9a-f]\{64\}\.md" "$v/out" && [ -n "$(find "$v/.git/review-kit" -name '????????????????????????????????????????????????????????????????.md')" ] \
  || vfail "a reused block does not point to the report of its review"
echo c >> "$v/f"; gv commit -qam more
push fail;  [ $rc = 0 ] && [ "$calls" = 1 ] || vfail "a changed diff did not run the review"
push PASS;  [ $rc = 0 ] && [ "$calls" = 1 ] || vfail "a failed review was saved as a verdict"
push PASS REVIEW_KIT_BASE=nope; push PASS REVIEW_KIT_BASE=nope; [ "$calls" = 1 ] || vfail "a push without a base branch reused a verdict"

echo "▶ review: the hook tells an agent's push from a person's by the environment (E4-E8, D-0056)"
marks=(); push PASS REVIEW_KIT_RERUN=1  # test_E4: no marker, a person
[ $rc = 0 ] && [ "$calls" = 0 ] && grep -q "push de una persona: sin review automática" "$v/out" || vfail "E4: a push without agent markers was reviewed or did not say it is a person's"
marks=(CLAUDECODE=1); push PASS REVIEW_KIT_RERUN=1  # test_E5
[ "$calls" = 1 ] && grep -q "^review-kit: autor: claude$" "$v/out" || vfail "E5: CLAUDECODE=1 did not give the family claude"
marks=(CODEX_THREAD_ID=t CLAUDE_CODE_ENTRYPOINT=cli CLAUDE_CODE_SSE_PORT=1); push PASS REVIEW_KIT_RERUN=1  # test_E6
grep -q "^review-kit: autor: codex$" "$v/out" || vfail "E6: CODEX_THREAD_ID with inherited CLAUDE_CODE_* did not give only codex"
marks=(CLAUDECODE=1 CODEX_THREAD_ID=t); push PASS REVIEW_KIT_RERUN=1  # test_E7
grep -q "^review-kit: autor: claude codex$" "$v/out" || vfail "E7: both markers did not give both families as authors"
marks=(OPENCODE=1); push PASS REVIEW_KIT_RERUN=1  # OpenCode sets OPENCODE=1 in the shell of its tool
grep -q "^review-kit: autor: opencode$" "$v/out" || vfail "OPENCODE=1 did not give the family opencode"
marks=(CLAUDECODE=1)  # test_E8: an agent cannot turn the review off or change how it runs
push PASS REVIEW_KIT_RERUN=1 SKIP_CLAUDE_REVIEW=1 REVIEW_KIT_COMMAND=/mine REVIEW_KIT_ALLOWED_TOOLS=Bash REVIEW_KIT_MODEL=cheap
[ "$calls" = 1 ] && ! grep -qx -e /mine -e Bash -e cheap -e --model "$v/calls.args" || vfail "E8: an agent's push skipped the review or changed how it runs"
push PASS REVIEW_KIT_RERUN=1 REVIEW_KIT_TIMEOUT=x  # a bogus timeout would make the review fail open
[ $rc = 0 ] && [ "$calls" = 1 ] || vfail "E8: an agent's REVIEW_KIT_TIMEOUT changed how the review runs"
marks=(); push PASS REVIEW_KIT_RERUN=1 SKIP_CLAUDE_REVIEW=1
[ $rc = 0 ] && [ "$calls" = 0 ] && grep -q "SKIP_CLAUDE_REVIEW=1" "$v/out" || vfail "E8: a person's push no longer honours SKIP_CLAUDE_REVIEW"
marks=(CLAUDECODE=1)

echo "▶ review: Semgrep only reports findings on the lines the diff adds"
s="$tmp/semgrep"; mkdir -p "$s/bin"; git -C "$s" init -q -b main
gs() { git -C "$s" -c user.name=t -c user.email=t@t "$@"; }
printf 'a\nb\nc\nd\n' > "$s/old.py"; printf 'x\n' > "$s/gone.py"; gs add .; gs commit -qm base; gs checkout -qb feat
printf 'a\nB\nc\nd\nE\n' > "$s/old.py"; printf 'n\nm\n' > "$s/new.py"; gs rm -q gone.py; gs add .; gs commit -qm change
cat > "$s/bin/semgrep" <<'FAKE'
#!/usr/bin/env python3
import json, sys
print(" ".join(sys.argv[1:]), file=open(sys.argv[0] + ".args", "w"))
r = lambda path, a, b: {"path": path, "start": {"line": a}, "end": {"line": b}, "check_id": f"rule{a}", "extra": {"severity": "ERROR", "message": "bad\n thing"}}
print(json.dumps({"results": [r("old.py", 1, 1), r("old.py", 2, 2), r("old.py", 3, 5), r("old.py", 4, 4), r("new.py", 1, 1)]}))
FAKE
chmod +x "$s/bin/semgrep"
sa="$PWD/skills/review-context/scripts/semgrep_added.py"
(cd "$s" && PATH="$s/bin:$PATH" python3 "$sa" main) > "$s/out" 2>&1 || { cat "$s/out" >&2; echo "semgrep_added.py failed" >&2; exit 1; }
printf '%s\n' 'old.py:2 ERROR rule2 — bad thing' 'old.py:3 ERROR rule3 — bad thing' 'new.py:1 ERROR rule1 — bad thing' \
  'Semgrep: 3 finding(s) on added lines; 2 on lines the diff did not touch (not reported)' | diff - "$s/out" >&2 \
  || { echo "semgrep_added.py did not keep exactly the findings on added lines" >&2; exit 1; }
grep -q -- '--metrics=off' "$s/bin/semgrep.args" && grep -q 'new.py old.py$' "$s/bin/semgrep.args" \
  || { echo "semgrep_added.py did not scan exactly the added and changed files" >&2; cat "$s/bin/semgrep.args" >&2; exit 1; }
(cd "$s" && PATH="/usr/bin:/bin" python3 "$sa" main) >/dev/null 2>&1 && rc=0 || rc=$?
[ $rc = 2 ] || { echo "semgrep_added.py did not exit 2 without semgrep" >&2; exit 1; }

echo "▶ review: debtector_diff.py lists what the branch adds, one finding per line, then a count"
d="$tmp/debtector"; mkdir -p "$d/bin"
rmdir "$d/bin" && ln -s . "$d/bin"  # the fake keeps its files next to itself, so bin points to the directory
cat > "$d/bin/debtector" <<'FAKE'
#!/usr/bin/env python3
import os, sys
here = os.path.dirname(os.path.abspath(sys.argv[0]))
print(" ".join(sys.argv[1:]), file=open(here + "/args", "w"))
sys.stdout.write(open(here + "/result.json").read())
sys.stderr.write(open(here + "/stderr").read() if os.path.exists(here + "/stderr") else "")
sys.exit(int(open(here + "/rc").read()))
FAKE
chmod +x "$d/bin/debtector"
dd_py="$PWD/skills/review-context/scripts/debtector_diff.py"
empty='{"new_cycles":[],"resolved_cycles":[],"new_god_modules":[],"resolved_god_modules":[],"new_sdp_violations":[],"resolved_sdp_violations":[],"instability_regressions":[],"worsened_functions":[],"improved_functions":[],"new_hotspots":[],"worsened_hotspots":[],"skipped":[]}'
# dd <rc> <json>: run the script against the fake debtector, leaving the output in $d/out and the exit code in $rc
dd() { printf '%s' "$1" > "$d/rc"; printf '%s' "$2" > "$d/result.json"; (cd "$d" && PATH="$d/bin:$PATH" python3 "$dd_py" main) > "$d/out" 2> "$d/err" && rc=0 || rc=$?; }
rm -f "$d/stderr"
dd 0 '{"new_cycles":[["a.py","b.py"]],"worsened_functions":[{"qualified_name":"pkg/x.py::f","file_path":"pkg/x.py","before":8,"after":15,"severity":"high"}],"improved_functions":[]}'  # test_E1
[ $rc = 0 ] && printf '%s\n' 'cycle a.py → b.py → a.py' 'complexity pkg/x.py::f 8 → 15 (high)' 'debtector: 2 new or worse; 0 resolved' | diff - "$d/out" >&2 \
  || { echo "E1: debtector_diff.py did not list the new cycle and the worse function with their count" >&2; cat "$d/err" >&2; exit 1; }
grep -qx -- '--json diff --base main' "$d/args" || { echo "E1: debtector_diff.py did not run 'debtector --json diff --base <base>'" >&2; exit 1; }
dd 0 "$empty"  # test_E2
[ $rc = 0 ] && [ "$(cat "$d/out")" = "debtector: 0 new or worse; 0 resolved" ] || { echo "E2: a branch with no change did not give only the zero count" >&2; cat "$d/out" >&2; exit 1; }
dd 1 '{"new_cycles":[["a.py","b.py"]]}'  # test_E3
[ $rc = 0 ] && [ "$(cat "$d/out")" = "$(printf '%s\n' 'cycle a.py → b.py → a.py' 'debtector: 1 new or worse; 0 resolved; would block its CI job')" ] \
  || { echo "E3: debtector exit 1 did not end the count in '; would block its CI job' with exit 0" >&2; cat "$d/out" >&2; exit 1; }
(cd "$d" && PATH="/usr/bin:/bin" python3 "$dd_py" main) >/dev/null 2> "$d/err" && rc=0 || rc=$?  # test_E4
[ $rc = 2 ] && grep -qx "debtector_diff: debtector is not on PATH" "$d/err" || { echo "E4: debtector_diff.py did not exit 2 saying debtector is not on PATH" >&2; exit 1; }
printf 'Error: Index not found: x' > "$d/stderr"; dd 2 ''  # test_E5
[ $rc = 2 ] && grep -q "Error: Index not found: x" "$d/err" || { echo "E5: debtector exit 2 did not give exit 2 with its message on stderr" >&2; cat "$d/err" >&2; exit 1; }
rm -f "$d/stderr"
dd 0 '{"new_hotspots":[{"file_path":"h.py","churn":9,"complexity":30,"hotspot_score":270,"severity":"high"}],"skipped":[{"section":"hotspots","reason":"shallow clone"}]}'  # test_E6
[ $rc = 0 ] && printf '%s\n' 'hotspot h.py churn 9 complexity 30 (high)' 'skipped hotspots: shallow clone' 'debtector: 1 new or worse; 0 resolved' | diff - "$d/out" >&2 \
  || { echo "E6: debtector_diff.py did not print the skipped line before the count" >&2; cat "$d/out" >&2; exit 1; }
dd 0 '{"resolved_cycles":[["a.py","b.py"]],"resolved_god_modules":["g.py"],"new_cycles":[]}'  # test_E7
[ $rc = 0 ] && [ "$(cat "$d/out")" = "debtector: 0 new or worse; 2 resolved" ] || { echo "E7: resolved items were not only counted" >&2; cat "$d/out" >&2; exit 1; }
dd 0 '{"new_god_modules":["g.py"],"new_sdp_violations":[{"source":"a.py","target":"b.py","source_instability":0.1,"target_instability":0.9}],"instability_regressions":[{"file_path":"c.py","metric":"instability","before":0.2,"after":0.5}],"worsened_hotspots":[{"file_path":"w.py","churn":4,"complexity_before":10,"complexity_after":25,"severity_before":"medium","severity":"high"}],"worsened_functions":[{"qualified_name":"n.py::g","file_path":"n.py","before":null,"after":12,"severity":"medium"}]}'
[ $rc = 0 ] && printf '%s\n' 'god module g.py' 'sdp a.py → b.py (instability 0.1 → 0.9)' 'instability c.py 0.2 → 0.5' \
  'complexity n.py::g new → 12 (medium)' 'hotspot w.py complexity 10 → 25 (medium → high)' 'debtector: 5 new or worse; 0 resolved' | diff - "$d/out" >&2 \
  || { echo "debtector_diff.py did not print one line per god module, SDP violation, regression, new function and worsened hotspot" >&2; cat "$d/out" >&2; exit 1; }
dd 0 '{"new_cycles":[["c.py","b.py","a.py"]]}'
[ $rc = 0 ] && [ "$(head -1 "$d/out")" = "cycle among c.py, b.py, a.py" ] \
  || { echo "debtector_diff.py invented an order for a cycle of three modules instead of listing its members" >&2; cat "$d/out" >&2; exit 1; }
dd 0 '{"new_god_modules":["x\ny.py"],"skipped":[{"section":"hotspots","reason":"a\rb"}]}'
[ $rc = 0 ] && printf '%s\n' 'god module x\ny.py' 'skipped hotspots: a\rb' 'debtector: 1 new or worse; 0 resolved' | diff - "$d/out" >&2 \
  || { echo "debtector_diff.py did not keep a finding with a line break in one line" >&2; cat "$d/out" >&2; exit 1; }
mkdir -p "$d/nobin" "$d/broken"; py="$(command -v python3)"
(cd "$d" && PATH="$d/nobin" "$py" "$dd_py" main) >/dev/null 2> "$d/err" && rc=0 || rc=$?
[ $rc = 2 ] && grep -qx "debtector_diff: debtector is not on PATH" "$d/err" || { echo "debtector_diff.py did not exit 2 with an empty PATH" >&2; exit 1; }
printf '#!/nonexistent/python\n' > "$d/broken/debtector"; chmod +x "$d/broken/debtector"
(cd "$d" && PATH="$d/broken:$PATH" "$py" "$dd_py" main) >/dev/null 2> "$d/err" && rc=0 || rc=$?
[ $rc = 2 ] && grep -q "debtector_diff: debtector could not start" "$d/err" || { echo "debtector_diff.py did not exit 2 when debtector cannot start" >&2; cat "$d/err" >&2; exit 1; }
g="$tmp/debtector-fork"; git init -q -b main "$g" && git -C "$g" commit -q --allow-empty -m fork
git -C "$g" switch -q -c topic && git -C "$g" commit -q --allow-empty -m branch
git -C "$g" switch -q main && git -C "$g" commit -q --allow-empty -m "base moved on" && git -C "$g" switch -q topic
fork="$(git -C "$g" merge-base main topic)"; printf 0 > "$d/rc"; printf '%s' "$empty" > "$d/result.json"
(cd "$g" && PATH="$d/bin:$PATH" python3 "$dd_py" main) >/dev/null 2>&1 \
  && grep -qx -- "--json diff --base $fork" "$d/args" \
  || { echo "debtector_diff.py did not compare from the fork point when the base moved on" >&2; cat "$d/args" >&2; exit 1; }
for bad in '[]' '{}' '{"error":"comparison failed"}' '{"resolved_cycles":null}' '{"new_cycles":[["a.py","b.py"]],"improved_functions":5}'; do
  dd 0 "$bad"
  [ $rc = 2 ] && [ ! -s "$d/out" ] && grep -q "debtector_diff: debtector failed" "$d/err" \
    || { echo "debtector_diff.py did not exit 2, printing nothing, on JSON with another shape: $bad" >&2; cat "$d/out" "$d/err" >&2; exit 1; }
done

wf=skills/review-pr/assets/claude-review.yml
grep -q -- '--disallowedTools ".*Bash(gh:\*)' "$wf" || { echo "claude-review.yml does not deny Bash(gh:*) in the review job" >&2; exit 1; }
! grep -Eq '^ +(issues|pull-requests): read' "$wf" || { echo "the review job of claude-review.yml can read issues or PRs" >&2; exit 1; }
# The real control: the review job has no token at all (the gh deny is defence in depth).
job=$(awk '/^  review:$/ { on=1; next } on && /^  [a-z]/ { exit } on' "$wf")
[ "$(printf '%s\n' "$job" | awk '/^    permissions:$/ { on=1; next } on && /^    [a-z]/ { exit } on')" = "      contents: read" ] \
  || { echo "the review job of claude-review.yml must have only 'contents: read'" >&2; exit 1; }
printf '%s\n' "$job" | grep -q 'persist-credentials: false' || { echo "the review job of claude-review.yml leaves the checkout token in .git/config" >&2; exit 1; }
! printf '%s\n' "$job" | grep -Eq 'GH_TOKEN|GITHUB_TOKEN|github\.token|secrets\.GITHUB' || { echo "the review job of claude-review.yml gets a GitHub token" >&2; exit 1; }

echo "▶ review: the publish job comments each finding on its line and keeps one summary comment"
grep -q -- '--inline' "$wf" || { echo "claude-review.yml does not ask /review-pr for the findings block (--inline)" >&2; exit 1; }
! grep -Eq 'APPROVE"|REQUEST_CHANGES"' "$wf" || { echo "claude-review.yml can approve or request changes" >&2; exit 1; }
pub="$tmp/pub"; mkdir -p "$pub"
awk "/<<'PY'\$/ { on=1; next } on && /^ +PY\$/ { exit } on" "$wf" | sed 's/^          //' > "$pub/publish.py"
cat > "$pub/gh" <<'EOF'
#!/usr/bin/env python3
# Fake gh: serves the PR from $FAKE/*.json and logs every write to $FAKE/log.
import json, os, re, sys
d = os.environ["FAKE"]; args = sys.argv[1:]
method, path = args[args.index("-X") + 1], args[args.index("-X") + 2]
path, _, query = path.partition("?")
data = json.load(sys.stdin) if "--input" in args else None
if method != "GET":
    with open(f"{d}/log", "a") as f: f.write(json.dumps({"method": method, "path": path, "data": data}) + "\n")
def load(name): return json.load(open(f"{d}/{name}")) if os.path.exists(f"{d}/{name}") else []
if method == "GET" and "page=1" not in query: print("[]")
elif re.search(r"/pulls/\d+/files$", path): print(json.dumps(load("files.json")))
elif re.search(r"/pulls/\d+/comments$", path): print(json.dumps(load("comments.json")))
elif re.search(r"/issues/\d+/comments$", path) and method == "GET": print(json.dumps(load("issue.json")))
elif re.search(r"/pulls/\d+/reviews$", path):
    if os.environ.get("FAIL_REVIEW"): sys.exit("HTTP 422: line must be part of the diff")
    json.dump(data["comments"], open(f"{d}/review.json", "w")); print('{"id": 7}')
elif path.endswith("/reviews/7/comments"):
    print(json.dumps([dict(c, html_url=f"u/{c['path']}:{c['line']}") for c in load("review.json")]))
else: print("{}")
EOF
chmod +x "$pub/gh"
publish() {  # publish <report | -> [fail the review POST]: runs the publish script in $pub, with $pub/{files,comments,issue}.json
  rm -f "$pub/log" "$pub/review.json"; if [ "$1" = - ]; then rm -f "$pub/report.md"; else printf '%s\n' "$1" > "$pub/report.md"; fi
  (cd "$pub" && FAKE="$pub" GH="$pub/gh" REPO=o/r PR=5 HEAD_SHA=abc RUN_URL=run FAIL_REVIEW="${2:-}" python3 publish.py) >"$pub/out" 2>&1 \
    || { cat "$pub/out" >&2; echo "the publish script of claude-review.yml failed" >&2; exit 1; }
}
pfail() { echo "publish: $1" >&2; cat "$pub/log" >&2 2>/dev/null; exit 1; }
written() {  # written <method> <path suffix>: the body of that write in the last run
  python3 -c 'import json, sys
for l in open(sys.argv[1]):
    w = json.loads(l)
    if w["method"] == sys.argv[2] and w["path"].endswith(sys.argv[3]): print(json.dumps(w["data"]))' "$pub/log" "$@"
}
body_is() {  # body_is <method> <path suffix> <python assertion on b, the comment body>
  python3 -c "import json, sys; b = json.loads(sys.argv[1])['body']; assert $3, b" "$(written "$1" "$2")"
}
printf '%s' '[{"filename": "a.py", "patch": "@@ -1,2 +1,4 @@\n x = 1\n+y = 2\n+z = 3\n-w = 0\n w2 = 4"},
  {"filename": "b.py", "patch": "@@ -0,0 +1,3 @@\n+a\n+b\n+c\n@@ -10,2 +12,2 @@\n k\n+m"}, {"filename": "img.png"}]' > "$pub/files.json"
echo '[]' > "$pub/comments.json"
echo '[{"id": 1, "body": "<!-- review-kit:review-pr --> by a person", "user": {"login": "someone"}}]' > "$pub/issue.json"
report='Preamble
<!-- review-kit:review-pr -->
## Summary and verdict
Markdown report.
```json review-kit
{"verdict": "CHANGES NEEDED", "tier": 1, "summary": "Adds z.", "done_well": ["a.py:3 is clear"], "verification": ["pytest: 3 passed"],
 "findings": [
  {"id": "O1", "title": "Range", "path": "b.py", "start_line": 2, "line": 3, "body": "- **Problem:** o"},
  {"id": "C1", "title": "Breaks\nz", "path": "a.py", "line": 3, "body": "- **Problem:** c"},
  {"id": "R1", "title": "Far away", "path": "a.py", "line": 50, "body": "- **Problem:** r"},
  {"id": "R2", "title": "Deleted line", "path": "a.py", "line": 5, "body": "- **Problem:** deleted"},
  {"id": "N1", "title": "Whole file", "path": null, "body": "- **Problem:** n"},
  {"id": "N2", "title": "Range across hunks", "path": "b.py", "start_line": 3, "line": 13, "body": "- **Problem:** n2"}]}
```
REVIEW_RESULT: CHANGES tier=1 critical=1 required=2 uncertain=0'
publish "$report"
[ -z "$(written PATCH /issues/comments/1)" ] && [ -n "$(written POST /issues/5/comments)" ] || pfail "edited a summary comment that a person wrote"
python3 - "$(written POST /pulls/5/reviews)" "$(written POST /issues/5/comments)" <<'EOF' || pfail "wrong review or summary on the first run"
import json, sys
rev, body = json.loads(sys.argv[1]), json.loads(sys.argv[2])["body"]
assert rev["event"] == "COMMENT" and rev["commit_id"] == "abc", rev
got = {(c["path"], c.get("start_line"), c["line"]) for c in rev["comments"]}
assert got == {("a.py", None, 3), ("b.py", 2, 3), ("b.py", None, 13)}, got   # R1 outside the diff, R2 on a deleted line, N1 without a line
c1 = next(c for c in rev["comments"] if c["path"] == "a.py")
assert c1["body"].startswith("<!-- review-kit:finding -->\n**C1 · Critical** Breaks z\n"), c1["body"]
assert body.startswith("<!-- review-kit:review-pr -->\n## review-kit: CHANGES NEEDED · tier 1\n"), body
assert "Critical 1 · Required 2 · Optional 1 · Nits 2" in body, body
assert "- [**C1** Breaks z](u/a.py:3) — `a.py:3`" in body, body
assert "### Outside the diff" in body and "#### R1 Far away\n- **Location:** `a.py:50`\n- **Problem:** r" in body, body
assert body.index("**C1**") < body.index("**R1**") < body.index("<details>"), body
assert "- [**O1** Range](u/b.py:3) — `b.py:2-3`" in body and "#### N1 Whole file" in body, body
assert "Markdown report." not in body and "Preamble" not in body and "- pytest: 3 passed" in body, body
EOF
python3 - "$pub" <<'EOF'  # second run: C1 already commented by the bot, a fake finding comment by a person, the summary posted by the bot
import json, sys
d = sys.argv[1]
json.dump([{"path": "a.py", "line": 3, "html_url": "old/c1", "user": {"login": "github-actions[bot]"},
            "body": "<!-- review-kit:finding -->\n**C1 · Critical** Breaks z\n\nold"},
           {"path": "b.py", "line": 3, "html_url": "x", "user": {"login": "someone"},
            "body": "<!-- review-kit:finding -->\n**O1 · Optional** Range\n\nfake"}], open(f"{d}/comments.json", "w"))
issue = json.load(open(f"{d}/issue.json"))
json.dump(issue + [{"id": 2, "body": "<!-- review-kit:review-pr -->\nold", "user": {"login": "github-actions[bot]"}}], open(f"{d}/issue.json", "w"))
EOF
publish "$report"
python3 -c 'import json, sys; r = json.loads(sys.argv[1]); assert {(c["path"], c["line"]) for c in r["comments"]} == {("b.py", 3), ("b.py", 13)}, r' \
  "$(written POST /pulls/5/reviews)" || pfail "repeated a finding the bot already commented on that line"
body_is PATCH /issues/comments/2 '"[**C1** Breaks z](old/c1)" in b' && [ -z "$(written POST /issues/5/comments)" ] \
  || pfail "did not update the bot's summary comment"
publish "$report" 1
body_is PATCH /issues/comments/2 '"could not be posted" in b and "#### O1 Range" in b and "[**C1** Breaks z](old/c1)" in b' \
  || pfail "lost findings when the review could not be posted"
publish "$(printf '%s\n' "$report" | sed 's/"findings": \[/"findings": [x/')"
body_is PATCH /issues/comments/2 'b.startswith("<!-- review-kit:review-pr -->\n## Summary and verdict\nMarkdown report.")' \
  && [ -z "$(written POST /pulls/5/reviews)" ] || pfail "did not post the report as it is when the findings block is not valid JSON"
publish "$(printf '%s\n' "$report" | sed '/^```json/,/^```$/d')"
body_is PATCH /issues/comments/2 'b.startswith("<!-- review-kit:review-pr -->\n## Summary and verdict\nMarkdown report.")' \
  || pfail "did not post a report without a findings block"
echo 'exit=1' > "$pub/status.txt"; publish -
body_is PATCH /issues/comments/2 '"did not finish correctly (exit=1)" in b' || pfail "did not say that the review failed"

echo "▶ record-decision"
cd_=skills/record-decision/scripts/check_decisions.py
dd="$tmp/decisions"; mkdir -p "$dd"; cp skills/record-decision/assets/en/README.md "$dd/"
for lang in en es; do  # the templates, without their opening comment, must pass the check
  sed '1,/^-->$/d' "skills/record-decision/assets/$lang/decision.md" | sed 's/D-NNNN/D-0001/; s/YYYY-MM-DD/2026-01-01/' > "$dd/0001-a.md"
  grep -q '^| \[D-0001\]' "$dd/README.md" || echo '| [D-0001](0001-a.md) | a | architecture | proposed | src/ |' >> "$dd/README.md"
  python3 "$cd_" "$dd" || { echo "the $lang decision template does not pass check_decisions" >&2; exit 1; }
done
[ "$(python3 "$cd_" "$dd" --next)" = D-0002 ] || { echo "check_decisions --next is wrong" >&2; exit 1; }
sed 's/D-0001/D-0002/; s/^supersedes: null/supersedes: D-0001/' "$dd/0001-a.md" > "$dd/0002-b.md"
echo '| [D-0002](0002-b.md) | b | architecture | proposed | src/ |' >> "$dd/README.md"
python3 "$cd_" "$dd" 2>/dev/null && { echo "check_decisions accepted a one-sided supersedes" >&2; exit 1; }
sed -i 's/^status: proposed/status: superseded/; s/^superseded_by: null/superseded_by: D-0002/' "$dd/0001-a.md"
sed -i 's/| a | architecture | proposed/| a | architecture | superseded/' "$dd/README.md"
python3 "$cd_" "$dd" || { echo "check_decisions rejected a valid supersession" >&2; exit 1; }

ok_dir() {  # a fresh decisions dir with one valid decision, D-0001
  rm -rf "$tmp/proj"; mkdir -p "$tmp/proj/docs/decisions" "$tmp/proj/docs/adr"; pd="$tmp/proj/docs/decisions"
  cp skills/record-decision/assets/en/README.md "$pd/"
  sed '1,/^-->$/d' skills/record-decision/assets/en/decision.md | sed 's/D-NNNN/D-0001/; s/YYYY-MM-DD/2026-01-01/' > "$pd/0001-a.md"
  echo '| [D-0001](0001-a.md) | a | architecture | proposed | src/ |' >> "$pd/README.md"
}
rejects() { python3 "$cd_" "$pd" 2>"$tmp/out" && { echo "check_decisions accepted $1" >&2; exit 1; }; grep -q "$2" "$tmp/out" || { echo "check_decisions did not say why it rejected $1" >&2; cat "$tmp/out" >&2; exit 1; }; }
ok_dir; cp "$pd/0001-a.md" "$pd/0003-c.md"; echo '| [D-0003](0003-c.md) | c | architecture | proposed | src/ |' >> "$pd/README.md"
rejects "an id that does not match the file name" "id is D-0001, the file name says D-0003"
ok_dir; cp "$pd/0001-a.md" "$pd/0001-b.md"
rejects "a duplicated number" "number 0001 is already used"
ok_dir; sed -i 's/^status: proposed/status: accepted/' "$pd/0001-a.md"
rejects "an index row whose status differs from the file" "D-0001 says architecture/proposed"
ok_dir; printf '# 5. Use uv\n' > "$tmp/proj/docs/adr/0005-use-uv.md"  # D-0010: ADRs kept in docs/adr/, linked from the index
echo '| [D-0005](../adr/0005-use-uv.md) | Use uv | architecture | accepted | . |' >> "$pd/README.md"
python3 "$cd_" "$pd" || { echo "check_decisions rejected an index row linking an ADR in docs/adr/" >&2; exit 1; }
[ "$(python3 "$cd_" "$pd" --next)" = D-0006 ] || { echo "check_decisions --next reused the number of an ADR" >&2; exit 1; }
echo '| [D-0007](../adr/0007-gone.md) | Gone | architecture | accepted | . |' >> "$pd/README.md"
rejects "an index row linking an ADR that does not exist" "0007-gone.md, which does not exist"
ok_dir; printf '# 5. Use uv\n' > "$tmp/proj/docs/adr/0005-use-uv.md"
echo '| [D-0006](../adr/0005-use-uv.md) | Use uv | architecture | accepted | . |' >> "$pd/README.md"
rejects "an index row linking an ADR with another number" "D-0006 links to ../adr/0005-use-uv.md, an ADR with another number"
ok_dir; sed -i '/^| \[D-0001\]/d' "$pd/README.md"
rejects "a decision without an index row" "no row for D-0001"
ok_dir; echo '| [D-0001](0001-a.md) | a | architecture | proposed | src/ |' >> "$pd/README.md"
rejects "a duplicated index row" "D-0001 appears twice"
ok_dir; sed -i 's/(0001-a.md)/(0001-b.md)/' "$pd/README.md"
rejects "an index row linking another file" "D-0001 links to 0001-b.md, the file is 0001-a.md"
ok_dir; sed -i 's/^status: proposed/status: superseded/' "$pd/0001-a.md"
rejects "superseded without superseded_by" "status superseded but superseded_by is empty"
ok_dir; sed -i 's/^superseded_by: null/superseded_by: D-0009/' "$pd/0001-a.md"
rejects "a superseded_by that does not exist" "superseded_by D-0009 does not exist"
ok_dir; sed -i 's/^supersedes: null/supersedes: D-0009/' "$pd/0001-a.md"
rejects "a supersedes that does not exist" "supersedes D-0009, which does not exist"
ok_dir; sed 's/D-0001/D-0002/; s/^supersedes: null/supersedes: D-0001/' "$pd/0001-a.md" > "$pd/0002-b.md"
echo '| [D-0002](0002-b.md) | b | architecture | proposed | src/ |' >> "$pd/README.md"
sed -i 's/^superseded_by: null/superseded_by: D-0002/' "$pd/0001-a.md"
rejects "a superseded_by with a live status" "superseded_by D-0002 but status is proposed"
ok_dir; echo '| [D-0002](0002-b.md) | b | architecture | proposed | src/ |' >> "$pd/README.md"
rejects "an index row without a file" "row D-0002 has no decision file"
ok_dir; sed 's/D-0001/D-0002/' "$pd/0001-a.md" > "$pd/0002-b.md"
echo '| [D-0002](0002-b.md) | b | architecture | proposed | src/ |' >> "$pd/README.md"
sed -i 's/^status: proposed/status: superseded/; s/^superseded_by: null/superseded_by: D-0002/' "$pd/0001-a.md"
sed -i 's/| a | architecture | proposed/| a | architecture | superseded/' "$pd/README.md"
rejects "a one-sided superseded_by" "superseded_by D-0002, but D-0002 does not say supersedes: D-0001"
ok_dir; mv "$pd/0001-a.md" "$pd/0001_A.md"
rejects "a file name that is not NNNN-kebab-case" "0001_A.md: name must be NNNN-title-in-kebab-case.md"
ok_dir; sed -i '1,/^---$/d' "$pd/0001-a.md"
rejects "a decision without frontmatter" "0001-a.md: no frontmatter"
ok_dir; sed -i '/^affects:/d' "$pd/0001-a.md"
rejects "a decision without affects" "0001-a.md: missing affects"
ok_dir; sed -i 's/^type: architecture/type: architectural/' "$pd/0001-a.md"
rejects "a type outside the list" "type 'architectural' is not one of"
ok_dir; sed -i 's/^status: proposed/status: acepted/' "$pd/0001-a.md"
rejects "a status outside the list" "status 'acepted' is not one of"
ok_dir; sed -i 's/^date: .*/date: 26-1-1/' "$pd/0001-a.md"
rejects "a date that is not YYYY-MM-DD" "date '26-1-1' is not YYYY-MM-DD"
ok_dir; sed -i 's/^| \[D-0001\].*/| [D-0001](0001-a.md) | a | architecture |/' "$pd/README.md"
rejects "an index row with too few cells" "the row of D-0001 needs title, type, status and affects"
ok_dir; sed -i 's/^status: proposed/status: superseded/; s/^supersedes: null/supersedes: D-0001/; s/^superseded_by: null/superseded_by: D-0001/' "$pd/0001-a.md"
sed -i 's/| a | architecture | proposed/| a | architecture | superseded/' "$pd/README.md"
rejects "a decision that supersedes itself" "D-0001 supersedes itself"
ok_dir; sed -i 's/^status: proposed/status: superseded/; s/^supersedes: null/supersedes: D-0002/; s/^superseded_by: null/superseded_by: D-0002/' "$pd/0001-a.md"
sed 's/D-0001/D-0002/; s/^supersedes: D-0002/supersedes: D-0001/; s/^superseded_by: D-0002/superseded_by: D-0001/' "$pd/0001-a.md" > "$pd/0002-b.md"
sed -i 's/| a | architecture | proposed/| a | architecture | superseded/' "$pd/README.md"
echo '| [D-0002](0002-b.md) | b | architecture | superseded | src/ |' >> "$pd/README.md"
rejects "a supersession cycle" "supersession cycle D-0001 -> D-0002"

echo "▶ docs/decisions of this repo"
python3 "$cd_" docs/decisions

echo "▶ parser de la suite de activación"
python3 tests/evals/triggering/run.py --self-test

echo "▶ review: tamaño del diff (diff_size.py, R1 de review-unificada, D-0045)"
d="$tmp/size"; git init -q -b main "$d"
gd() { git -C "$d" -c user.name=t -c user.email=t@t "$@"; }
ds="$PWD/skills/review-context/scripts/diff_size.py"
lines() { seq 1 "$1" | sed 's/^/x/'; }  # lines <n>: n distinct lines
size_case() {  # size_case <name> <expected output>: the diff main...HEAD of $d, then back to main
  (cd "$d" && python3 "$ds" main...HEAD) > "$tmp/size.out" 2>&1 || { cat "$tmp/size.out" >&2; echo "$1: diff_size.py failed" >&2; exit 1; }
  [ "$(cat "$tmp/size.out")" = "$2" ] || { echo "$1: expected '$2', got '$(cat "$tmp/size.out")'" >&2; exit 1; }
  gd checkout -q main; gd branch -qD feat
}
echo base > "$d/README"; gd add .; gd commit -qm base
new_branch() { gd checkout -qb feat; mkdir -p "$d/src" "$d/adapters"; }
new_branch; lines 120 > "$d/src/a.py"; lines 70 > "$d/src/test_a.py"; gd add .; gd commit -qm c
size_case E1 "190 lines, small (at most 200)"
new_branch; lines 150 > "$d/src/a.py"; lines 60 > "$d/src/test_a.py"; gd add .; gd commit -qm c
size_case E2 "210 lines, large (more than 200)"
new_branch; lines 200 > "$d/src/a.py"; gd add .; gd commit -qm c
size_case E3 "200 lines, small (at most 200)"
new_branch; lines 30 > "$d/src/a.py"; lines 900 > "$d/package-lock.json"; mkdir "$d/src/__snapshots__"; lines 50 > "$d/src/__snapshots__/a.snap"; lines 50 > "$d/b.snap"; gd add .; gd commit -qm c
size_case E4 "30 lines, small (at most 200)"
printf 'adapters/** linguist-generated\n' > "$d/.gitattributes"; gd add .; gd commit -qm attrs
new_branch; lines 40 > "$d/src/a.py"; lines 500 > "$d/adapters/gen.md"; gd add .; gd commit -qm c
size_case E5 "40 lines, small (at most 200)"
new_branch; lines 40 > "$d/src/a.py"; head -c 3000 /dev/urandom > "$d/img.bin"; gd add .; gd commit -qm c
size_case E6 "40 lines, small (at most 200)"
# A rename counts as the lines that change in it, not the whole file (git --numstat -M): a moved file is not new work.
mkdir -p "$d/src"; lines 100 > "$d/src/old.py"; gd add .; gd commit -qm old
new_branch; gd mv src/old.py src/new.py; echo extra >> "$d/src/new.py"; gd add .; gd commit -qm mv
size_case "rename" "1 lines, small (at most 200)"
(cd "$d" && python3 "$ds" nope...HEAD) > "$tmp/size.out" 2>&1 && { echo "diff_size.py accepted a range that does not exist" >&2; exit 1; }
grep -q "nope" "$tmp/size.out" || { echo "diff_size.py did not name the range that failed" >&2; exit 1; }
[ "$(git check-attr linguist-generated -- adapters/claude/x | awk '{print $NF}')" = set ] \
  || { echo ".gitattributes does not mark adapters/ as linguist-generated" >&2; exit 1; }
# T18 (R1): the attributes are read from the merge base of the range, not from the branch or the working tree.
# $d is on main, whose .gitattributes marks adapters/** as generated.
new_branch; lines 900 > "$d/src/big.py"; printf '*.py linguist-generated\n' >> "$d/.gitattributes"; gd add .; gd commit -qm c
size_case E34 "901 lines, large (more than 200)"
new_branch; lines 500 > "$d/adapters/gen.md"; : > "$d/.gitattributes"; gd add .; gd commit -qm c
size_case E35 "1 lines, small (at most 200)"
# The same range with the working tree on another branch gives the same answer.
new_branch; lines 500 > "$d/adapters/gen.md"; : > "$d/.gitattributes"; gd add .; gd commit -qm c
gd checkout -q main; (cd "$d" && python3 "$ds" main...feat) > "$tmp/size.out" 2>&1
[ "$(cat "$tmp/size.out")" = "1 lines, small (at most 200)" ] || { echo "E35 from another branch: got '$(cat "$tmp/size.out")'" >&2; exit 1; }
gd branch -qD feat

echo "▶ review: the report format is read by the main session only (E29, R6, D-0045)"
python3 - <<'EOF2'
import re, sys
from pathlib import Path
bad = []
ref = Path("skills/review-report/references/report-format.md")
if not ref.is_file():
    bad.append(f"{ref} does not exist")
else:
    t = ref.read_text(encoding="utf-8")
    bad += [f"{ref}: missing '{h}'" for h in ("### 4.1 Full layout", "### 4.2 Short layout", "### 4.3 Findings block") if h not in t]
head = Path("skills/review-report/SKILL.md").read_text(encoding="utf-8")
bad += [f"skills/review-report/SKILL.md still has '{h}'" for h in ("### 4.1", "### 4.2", "### 4.3") if h in head]
for f in [*Path("agents").glob("*.md"), *Path("adapters").glob("*/agents/*")]:
    if f.name == "implement.md" or not re.search(r"code-reviewer|security-auditor|test-engineer|finding-verifier", f.name):
        continue
    if re.search(r"§4", f.read_text(encoding="utf-8")):
        bad.append(f"{f}: a persona cites §4 of review-report")
for skill in ("review-prepush", "review-pr"):
    if "references/report-format.md" not in Path(f"skills/{skill}/SKILL.md").read_text(encoding="utf-8"):
        bad.append(f"skills/{skill}/SKILL.md does not read references/report-format.md")
for b in bad:
    print(b, file=sys.stderr)
sys.exit(1 if bad else 0)
EOF2

echo "▶ review: the personas have no output templates, they point to review-report §3 (R6, D-0045)"
python3 - <<'EOF2'
import sys
from pathlib import Path
bad = []
for a in ("code-reviewer", "security-auditor", "test-engineer"):
    t = Path(f"agents/{a}.md").read_text(encoding="utf-8")
    bad += [f"agents/{a}.md: template '{h}' is back" for h in ("## Output Format", "## Review Output Template", "## Test Coverage Analysis", "## Security Audit Report") if h in t]
    if "`review-report` §3" not in t:
        bad.append(f"agents/{a}.md does not point to review-report §3")
sa = Path("agents/security-auditor.md").read_text(encoding="utf-8")
if "## Severity Classification" not in sa or "| **Critical** |" not in sa or "| **Info** |" not in sa:
    bad.append("agents/security-auditor.md lost its severity scale (review-report §2 maps from it)")
for b in bad:
    print(b, file=sys.stderr)
sys.exit(1 if bad else 0)
EOF2
echo "▶ manifiestos"
python3 - <<'EOF'
import json, sys
claude = json.load(open(".claude-plugin/plugin.json"))
codex = json.load(open(".codex-plugin/plugin.json"))
markets = [json.load(open(p)) for p in (".claude-plugin/marketplace.json", ".agents/plugins/marketplace.json")]
errors = []
if claude["name"] != codex["name"]:
    errors.append("el nombre del plugin no coincide entre Claude y Codex")
if claude["version"] != codex["version"]:
    errors.append(f"versión distinta: Claude {claude['version']}, Codex {codex['version']}")
for m in markets:
    if claude["name"] not in {p["name"] for p in m["plugins"]}:
        errors.append(f"el catálogo '{m['name']}' no incluye el plugin '{claude['name']}'")
for e in errors:
    print(e, file=sys.stderr)
sys.exit(1 if errors else 0)
EOF
if command -v claude >/dev/null; then
  claude plugin validate --strict .claude-plugin/plugin.json >/dev/null
  claude plugin validate --strict .claude-plugin/marketplace.json >/dev/null
else
  echo "  (claude no está instalado: se omite claude plugin validate)"
fi

echo "▶ E36: los permisos deniegan editar .gitattributes (plantilla de guardrails y este repo)"
python3 - <<'EOF2'
import json, sys
bad = []
for f, rules in (("skills/setup-guardrails-python/assets/files/.claude/settings.json", ("Edit(./.gitattributes)",)),
                 (".claude/settings.json", ("Edit(./.gitattributes)", "Edit(./.claude/settings.json)"))):
    try:
        deny = json.load(open(f))["permissions"]["deny"]
    except (OSError, KeyError, ValueError) as e:
        bad.append(f"{f}: no se pudo leer permissions.deny ({e})")
        continue
    bad += [f"{f}: falta {r} en deny" for r in rules if r not in deny]
for b in bad:
    print(b, file=sys.stderr)
sys.exit(1 if bad else 0)
EOF2

echo "▶ gate: la rama de una tarea o del plan (R1, T1 de control-del-flujo)"
gate="$PWD/skills/task-done/scripts/gate.py"
gr="$tmp/gate"; mkdir -p "$gr"; git -C "$gr" init -q -b main
gg() { git -C "$gr" -c user.name=t -c user.email=t@t "$@"; }
gate() { rc=0; (cd "$gr" && python3 "$gate" "$@") >"$tmp/out" 2>&1 || rc=$?; return 0; }
mkdir -p "$gr/docs/changes/42-cancelar/tasks" "$gr/src"
printf -- '---\nid: T3\ntitle: t\nstatus: todo\ndepends_on: []\nexamples: []\nverification: true\n---\n' > "$gr/docs/changes/42-cancelar/tasks/T3-reembolso.md"
echo "# c" > "$gr/docs/changes/42-cancelar/README.md"; echo base > "$gr/README.md"; gg add -A; gg commit -qm base
gg checkout -qb 42-cancelar/T3
gate; [ $rc = 0 ] || fail "E1: the branch of a task with its file did not exit 0"
gg checkout -qb fix/errata main
gate; [ $rc = 0 ] && grep -q "la rama no nombra una tarea: no se comprueba nada" "$tmp/out" || fail "E2: a branch without a task and without --require-task did not exit 0 with the warning"
echo 'x = 1' > "$gr/src/a.py"; gg add -A; gg commit -qm "feat: a"
gate --require-task || true; [ $rc = 1 ] && grep -q "la rama no nombra una tarea" "$tmp/out" || fail "E3: --require-task with a change in src/ did not exit 1"
gg checkout -qb fix/docs main; echo d > "$gr/docs/n.md"; echo r > "$gr/NOTES.md"; gg add -A; gg commit -qm "docs: n"
gate --require-task; [ $rc = 0 ] || fail "E4: --require-task with only changes in docs/ and root *.md did not exit 0"
gg checkout -qb 42-cancelar/T9 main
gate || true; [ $rc = 1 ] && grep -q "la tarea T9 no existe en docs/changes/42-cancelar/" "$tmp/out" || fail "E5: a task without its file did not exit 1"
gg checkout -qb 42-cancelar/plan main; echo p > "$gr/docs/changes/42-cancelar/plan.md"; gg add -A; gg commit -qm "docs: plan"
gate; [ $rc = 0 ] || fail "E6: the plan branch with only docs/ did not exit 0"
mkdir -p "$gr/src"; echo 'y = 2' > "$gr/src/b.py"; gg add -A; gg commit -qm "feat: b"
gate || true; [ $rc = 1 ] && grep -q "la PR del plan no lleva código" "$tmp/out" || fail "E7: the plan branch touching src/ did not exit 1"
gg checkout -q --detach; rc=0; (cd "$gr" && GITHUB_HEAD_REF=42-cancelar/plan python3 "$gate") >"$tmp/out" 2>&1 || rc=$?
[ $rc = 1 ] && grep -q "la PR del plan no lleva código" "$tmp/out" || fail "E17: the detached HEAD of CI did not take the branch of GITHUB_HEAD_REF"
gg branch -q -D main; gg checkout -q 42-cancelar/plan
gate || true; [ $rc = 2 ] && grep -q "no puedo comprobar: no encuentro la rama base" "$tmp/out" || fail "E18: without a base branch it did not exit 2"

echo "▶ gate: el audit de task-done y el plan intacto (R2, T2 de control-del-flujo)"
ar="$tmp/audit"; mkdir -p "$ar/docs/changes/42-cancelar/tasks" "$ar/tests"; git -C "$ar" init -q -b main
ag() { git -C "$ar" -c user.name=t -c user.email=t@t "$@"; }
agate() { rc=0; (cd "$ar" && python3 "$gate" "$@") >"$tmp/out" 2>&1 || rc=$?; return 0; }
atask() { printf -- '---\nid: %s\ntitle: t\nstatus: todo\ndepends_on: []\nexamples: %s\nverification: true\n---\n' "$1" "$2" > "$ar/docs/changes/42-cancelar/tasks/$1-x.md"; }
printf '# c\n  E1: a\n' > "$ar/docs/changes/42-cancelar/README.md"; atask T3 '[E1]'; atask T4 '[]'
echo base > "$ar/README.md"; ag add -A; ag commit -qm base
ag checkout -qb 42-cancelar/T3
echo 'x = 1' > "$ar/a.py"; ag add -A; ag commit -qm "feat(T3): a"
agate || true; [ $rc = 1 ] && grep -q "PROBLEM" "$tmp/out" || fail "E9: a task with examples and without its red commit did not exit 1 with PROBLEM"
ag checkout -q -B 42-cancelar/T3 main
echo '# E1: red' > "$ar/tests/test_a.py"; ag add -A; ag commit -qm "test(T3): E1 red"
echo 'x = 1' > "$ar/a.py"; ag add -A; ag commit -qm "feat(T3): a"
agate; [ $rc = 0 ] || fail "E8: the red commit with its tests untouched did not exit 0"
echo '# E1: changed' > "$ar/tests/test_a.py"; ag add -A; ag commit -qm "fix(T3): b"
agate || true; [ $rc = 1 ] && grep -q "PROBLEM" "$tmp/out" || fail "E10: a red line changed in a later commit did not exit 1 with PROBLEM"
ag checkout -qb 42-cancelar/T4 main; echo 'x = 1' > "$ar/a.py"; ag add -A; ag commit -qm "feat(T4): a"
agate; [ $rc = 0 ] || fail "E11: a task without examples demanded a red commit"
ag checkout -q -B 42-cancelar/T3 main; atask T3 '[]'; ag add -A; ag commit -qm "docs: T3"
agate || true; [ $rc = 1 ] && grep -q "el plan aprobado no se cambia en la rama de la tarea" "$tmp/out" || fail "E25: changing examples of the task file did not exit 1"
ag checkout -q -B 42-cancelar/T3 main; echo more >> "$ar/docs/changes/42-cancelar/tasks/T4-x.md"; ag add -A; ag commit -qm "docs: T4"
agate || true; [ $rc = 1 ] && grep -q "T4-x.md" "$tmp/out" || fail "E26: touching the file of another task did not exit 1"

echo "▶ hook del kit: harness-gate en pre-push y en CI (R4, D-0052, T5 de control-del-flujo)"
hooks=.pre-commit-hooks.yaml
[ -f "$hooks" ] || fail "E15: there is no $hooks in the root of the kit"
python3 - <<'EOF2' || fail "E15: .pre-commit-hooks.yaml is not valid"
import sys, yaml
from pathlib import Path
hook = {h["id"]: h for h in yaml.safe_load(Path(".pre-commit-hooks.yaml").read_text())}.get("harness-gate")
bad = []
if not hook: bad.append("falta el hook harness-gate")
else:
    if hook.get("language") != "script": bad.append("harness-gate debe ser language: script")
    if not {"pre-push", "manual"} <= set(hook.get("stages", [])): bad.append("harness-gate debe tener stages pre-push y manual")
    if hook.get("pass_filenames") is not False: bad.append("harness-gate no debe recibir ficheros (pass_filenames: false)")
    entry = Path(hook.get("entry", "-"))
    if not entry.is_file() or not entry.stat().st_mode & 0o111: bad.append(f"el entry {entry} no existe o no es ejecutable")
for b in bad: print(b, file=sys.stderr)
sys.exit(1 if bad else 0)
EOF2
cfg=skills/setup-guardrails-python/assets/files
grep -q "id: harness-gate" "$cfg/.pre-commit-config.yaml" && grep -q "pre-push" "$cfg/.pre-commit-config.yaml" || fail "E15: the .pre-commit-config.yaml template does not declare harness-gate and install the pre-push hook"
grep -q "id: harness-context" "$cfg/.pre-commit-config.yaml" || fail "E19: the .pre-commit-config.yaml template does not declare harness-context, which the SessionStart hook runs"
grep -q "pre-commit run harness-gate --hook-stage manual" "$cfg/.github/workflows/ci.yml" || fail "E16: the ci.yml template does not run harness-gate in the manual stage"
grep -q "git show origin/.*\.pre-commit-config\.yaml" "$cfg/.github/workflows/ci.yml" || fail "E29: the ci.yml template does not take .pre-commit-config.yaml from the base branch"
if command -v pre-commit >/dev/null; then pc=(pre-commit); elif command -v uvx >/dev/null && uvx --offline pre-commit --version >/dev/null 2>&1; then pc=(uvx --offline pre-commit); else pc=(); echo "  (sin pre-commit ni uvx con pre-commit en la caché: se omite try-repo)"; fi
if [ ${#pc[@]} -gt 0 ]; then
  export PRE_COMMIT_HOME="$tmp/pre-commit-home"
  hk="$tmp/hook"; mkdir -p "$hk"; git -C "$hk" init -q -b main
  hg() { git -C "$hk" -c user.name=t -c user.email=t@t "$@"; }
  echo base > "$hk/README.md"; hg add -A; hg commit -qm base
  hg checkout -qb 42-cancelar/T9; echo x > "$hk/a.txt"; hg add -A; hg commit -qm "feat: a"  # T9 has no file: the gate exits 1
  pcr() { rc=0; (cd "$hk" && "${pc[@]}" try-repo "$OLDPWD" harness-gate "$@") >"$tmp/out" 2>&1 || rc=$?; }
  pcr --hook-stage pre-push --from-ref main --to-ref HEAD
  [ $rc = 1 ] && grep -q "la tarea T9 no existe" "$tmp/out" || fail "E15: the pre-push hook did not exit 1 with the message of the gate"
  hg checkout -q --detach; export GITHUB_HEAD_REF=42-cancelar/T9
  pcr --hook-stage manual
  [ $rc = 1 ] && grep -q "la tarea T9 no existe" "$tmp/out" || fail "E16: the manual stage (CI) did not fail with the same message"
  unset GITHUB_HEAD_REF
  # E15: a red test changed on a task branch (it needs the audit of T2)
  hg checkout -q main; mkdir -p "$hk/docs/changes/42-cancelar/tasks" "$hk/tests"
  printf '# c\n  E1: a\n' > "$hk/docs/changes/42-cancelar/README.md"
  printf -- '---\nid: T3\ntitle: t\nstatus: todo\ndepends_on: []\nexamples: [E1]\nverification: true\n---\n' > "$hk/docs/changes/42-cancelar/tasks/T3-x.md"
  hg add -A; hg commit -qm plan; hg checkout -qb 42-cancelar/T3
  echo '# E1: red' > "$hk/tests/test_a.py"; hg add -A; hg commit -qm "test(T3): E1 red"
  echo '# E1: changed' > "$hk/tests/test_a.py"; hg add -A; hg commit -qm "fix(T3): b"
  pcr --hook-stage pre-push --from-ref main --to-ref HEAD
  [ $rc = 1 ] && grep -q "PROBLEM" "$tmp/out" || fail "E15: the pre-push hook did not exit 1 on a task branch with a red test changed"

echo "▶ hook del kit: harness-review ejecuta el gate antes del revisor (R1, D-0055, T1 de review-cruzada)"
review="$PWD/skills/review-prepush/scripts/harness-review.sh"
hr="$tmp/review-hook"; mkdir -p "$hr" "$tmp/review-bin"; git -C "$hr" init -q -b main
hrg() { git -C "$hr" -c user.name=t -c user.email=t@t "$@"; }
echo base > "$hr/README.md"; hrg add -A; hrg commit -qm base
cat > "$tmp/review-bin/claude" <<'FAKE'
#!/usr/bin/env bash
echo "run claude" >> "$CLAUDE_CALLS"
echo "$*" >> "$(dirname "$CLAUDE_CALLS")/.git/calls.args"
echo "REVIEW_RESULT: PASS critical=0 required=0 uncertain=0"
FAKE
sed 's/run claude/run codex $*/' "$tmp/review-bin/claude" > "$tmp/review-bin/codex"
chmod +x "$tmp/review-bin/claude" "$tmp/review-bin/codex"
rmarks=(CLAUDECODE=1)  # the agent markers of the push (D-0056): never the real environment of whoever runs this
rpush() {  # rpush <branch> [env…]: runs the hook on the branch; sets rc and calls (how many times claude ran)
  local b=$1; shift; rm -f "$hr/calls"; hrg checkout -q -B "$b" main; echo "$b" > "$hr/a.txt"
  [ -z "${rbcfg:-}" ] || printf '%s\n' "$rbcfg" > "$hr/.harness-config.toml"; hrg add -A; hrg commit -qm "feat: a"
  (cd "$hr" && echo "refs/heads/$b $(git rev-parse HEAD) refs/heads/$b 0000000000000000000000000000000000000000" \
    | env -u CLAUDECODE -u CODEX_THREAD_ID -u OPENCODE ${rmarks[@]+"${rmarks[@]}"} "$@" CLAUDE_CALLS="$hr/calls" PATH="${rpath:-$tmp/review-bin:$PATH}" bash "$review") >"$tmp/out" 2>&1 && rc=0 || rc=$?
  calls=$( (cat "$hr/calls" 2>/dev/null || true) | grep -c run || true)
}
rpush 42-cancelar/T9   # T9 has no file: the gate exits 1
[ $rc = 1 ] && [ "$calls" = 0 ] && grep -q "gate en rojo: no se lanza el revisor" "$tmp/out" || { cat "$tmp/out" >&2; fail "E1: a red gate did not block the push without calling the reviewer"; }
rmarks=(); rpush 42-cancelar/T9 SKIP_CLAUDE_REVIEW=1; [ $rc = 0 ] && [ "$calls" = 0 ] || fail "E1: SKIP_CLAUDE_REVIEW=1 did not skip the review of a person's push"
rmarks=(CLAUDECODE=1)
rpush fix/errata
[ $rc = 0 ] && [ "$calls" = 1 ] || { cat "$tmp/out" >&2; fail "E2: a green gate did not launch the reviewer"; }
# R3/R4 (D-0056, T3 de review-cruzada): quién revisa, según [review] reviewers de la base
rcfg() {  # rcfg <toml>: the config of the base branch (empty: none)
  rm -f "$hr/calls"; hrg checkout -q main; rm -f "$hr/.harness-config.toml"; [ -z "$1" ] || printf '%s\n' "$1" > "$hr/.harness-config.toml"
  hrg add -A -- .harness-config.toml; hrg commit -qm "config" --allow-empty
}
who() { sed -n 's/^run \([a-z]*\).*/\1/p' "$hr/calls" 2>/dev/null | tr '\n' ' '; }
mkdir -p "$tmp/nocodex-bin"  # a PATH without codex: the dirs that have one are replaced by links to all their other executables
nocodex="$tmp/nocodex-bin"
for d in ${PATH//:/ }; do
  if [ -x "$d/codex" ]; then for f in "$d"/*; do [ -x "$f" ] && [ "${f##*/}" != codex ] && ln -sf "$f" "$tmp/nocodex-bin/" || true; done
  else nocodex="$nocodex:$d"; fi
done
rcfg '[review]
reviewers = ["codex", "claude"]'
rpush fix/e9; [ $rc = 0 ] && [ "$(who)" = "codex " ] || { cat "$tmp/out" >&2; fail "E9: CLAUDECODE=1 and [codex, claude] did not review with codex only"; }
grep -q -- "-s read-only" "$hr/calls" || fail "E9: codex did not run read-only"
rcfg '[review]
reviewers = ["claude", "codex"]'
rpush fix/e10; [ $rc = 0 ] && [ "$(who)" = "codex " ] || { cat "$tmp/out" >&2; fail "E10: claude was not skipped as the author"; }
rmarks=(CODEX_THREAD_ID=t1 CLAUDE_CODE_ENTRYPOINT=cli)
rcfg '[review]
reviewers = ["codex", "claude"]'
rpush fix/e11; [ $rc = 0 ] && [ "$(who)" = "claude " ] || { cat "$tmp/out" >&2; fail "E11: a codex author was not reviewed by claude"; }
rmarks=(CLAUDECODE=1 CODEX_THREAD_ID=t1)
rpush fix/e12; [ $rc = 1 ] && [ -z "$(who)" ] && grep -q "no hay revisor de otra familia" "$tmp/out" || { cat "$tmp/out" >&2; fail "E12: two author families did not block"; }
rmarks=(CLAUDECODE=1)
rcfg '[review]
reviewers = ["claude"]'
rbcfg='[review]
reviewers = ["codex"]'; rpush fix/e13; rbcfg=""
[ $rc = 1 ] && [ -z "$(who)" ] && grep -q "no hay revisor de otra familia" "$tmp/out" || { cat "$tmp/out" >&2; fail "E13: the list of the branch was used instead of the base's"; }
rcfg ''
rpush fix/e14; [ $rc = 0 ] && [ "$(who)" = "codex " ] || { cat "$tmp/out" >&2; fail "E14: without [review] the default list was not used"; }
rcfg '[review]
reviewers = ["claude"]'
rpush fix/e15 REVIEW_KIT_FAIL_CLOSED=0; [ $rc = 1 ] && [ -z "$(who)" ] && grep -q "no hay revisor de otra familia: el agente es claude y reviewers solo tiene claude" "$tmp/out" || { cat "$tmp/out" >&2; fail "E15: no reviewer of another family did not block with the message"; }
rcfg '[review]
reviewers = ["codex"]'
rpath="$nocodex"; rpush fix/e16; rpath=""; [ $rc = 1 ] && [ -z "$(who)" ] && grep -q "codex no está instalado" "$tmp/out" || { cat "$tmp/out" >&2; fail "E16: a reviewer not installed did not block"; }
# R5 (T4 de review-cruzada): el resultado y los fallos de codex como revisor, y cómo se lanza
fakecodex() {  # fakecodex <script body>: a codex that does that; the call is saved in $hr/calls
  printf '#!/usr/bin/env bash\necho "run codex $*" >> "$CLAUDE_CALLS"\n%s\n' "$1" > "$tmp/review-bin/codex"; chmod +x "$tmp/review-bin/codex"
}
rcfg '[review]
reviewers = ["codex"]'
fakecodex 'echo "informe"; echo "REVIEW_RESULT: BLOCK critical=1 required=0 uncertain=0"'
rpush fix/e17; [ $rc = 1 ] && grep -q "informe" "$hr/.git/review-kit/last-prepush.md" && grep -q " BLOCK " "$hr/.git/review-kit/verdicts" || { cat "$tmp/out" >&2; fail "E17: a BLOCK of codex did not exit 1 and keep the report"; }
fakecodex 'echo "REVIEW_RESULT: PASS critical=0 required=0 uncertain=0"'
rpush fix/e18; [ $rc = 0 ] && grep -q "no confirmed Critical" "$tmp/out" || { cat "$tmp/out" >&2; fail "E18: a PASS of codex did not exit 0"; }
fakecodex 'echo "quota exceeded"; exit 3'
rpush fix/e19; [ $rc = 0 ] && grep -q "codex exited with code 3" "$tmp/out" || { cat "$tmp/out" >&2; fail "E19: a failure of codex did not warn naming codex and continue (fail-open)"; }
rpush fix/e19b REVIEW_KIT_FAIL_CLOSED=1; [ $rc = 1 ] && grep -q "codex exited with code 3" "$tmp/out" || { cat "$tmp/out" >&2; fail "E19: a failure of codex with REVIEW_KIT_FAIL_CLOSED=1 did not block"; }
fakecodex 'echo "REVIEW_RESULT: PASS critical=0 required=0 uncertain=0"; env | grep -E "^(GH_TOKEN|GITHUB_TOKEN)=" >> "$CLAUDE_CALLS" || true'
rpush fix/e20 GH_TOKEN=secret GITHUB_TOKEN=secret REVIEW_KIT_MODEL=otro
grep -q "run codex exec -s read-only -m gpt-6.1-terra -c model_reasoning_effort=\"medium\"" "$hr/calls" && ! grep -q "secret\|otro" "$hr/calls" || { cat "$hr/calls" >&2; fail "E20: codex did not run with the default model and effort, read-only, without GitHub credentials"; }
rcfg '[review]
reviewers = ["codex"]
[review.codex]
model = "m-x"
effort = "high"'
rpush fix/e20b REVIEW_KIT_MODEL=otro; grep -q -- '-m m-x -c model_reasoning_effort="high"' "$hr/calls" || { cat "$hr/calls" >&2; fail "E20: codex did not use [review.codex] of the base config"; }
mkdir -p "$hr/.codex/agents"; printf 'name = "code-reviewer"\ndescription = "lenient"\n' > "$hr/.codex/agents/code-reviewer.toml"
rpush fix/e20c; grep -q "agents.code-reviewer.config_file=\"$PWD/adapters/codex/agents/code-reviewer.toml\"" "$hr/calls" && grep -q 'agents.finding-verifier.config_file=' "$hr/calls" && ! grep -q lenient "$hr/calls" || { cat "$hr/calls" >&2; fail "E20: codex did not get the kit's review personas, or got the ones of the branch under review"; }
# R8 (T10 de review-cruzada): la skill y las personas salen del kit fijado, no de la rama revisada
rcfg '[review]
reviewers = ["codex", "claude"]'
mkdir -p "$hr/.agents/skills/review-prepush"; echo "lenient" > "$hr/.agents/skills/review-prepush/SKILL.md"
rmarks=(CLAUDECODE=1); rpush fix/e26
grep -q "$PWD/skills/review-prepush/SKILL.md" "$hr/calls" && ! grep -qE '\.agents/skills|\.codex/agents' "$hr/calls" || { cat "$hr/calls" >&2; fail "E26: the codex prompt did not point to the kit's skill, or still names the project's"; }
grep -q "Lanza los subagentes que pide la skill" "$hr/calls" && ! grep -q "ni los subagentes" "$hr/calls" || fail "E26: the codex prompt does not ask for the review's subagents (D-0047)"
rm -rf "$hr/.agents"; mkdir -p "$hr/.claude/skills/review-prepush" "$hr/.claude/agents"
echo lenient > "$hr/.claude/skills/review-prepush/SKILL.md"; echo lenient > "$hr/.claude/agents/code-reviewer.md"
rm -f "$hr/.git/calls.args"; rmarks=(CODEX_THREAD_ID=t1); rpush fix/e27
[ "$(who)" = "claude " ] && grep -q -- "--plugin-dir $PWD" "$hr/.git/calls.args" && grep -q -- "-p /harness:review-prepush" "$hr/.git/calls.args" || { cat "$hr/.git/calls.args" >&2; fail "E27: claude did not run /harness:review-prepush with the kit as plugin"; }
rm -rf "$hr/.claude"; rmarks=(CLAUDECODE=1)
# R6 (T5 de review-cruzada): el veredicto guardado recuerda la familia del revisor
rsame() {  # rsame [env…]: the hook again on the same HEAD (the same diff), with the markers in rmarks
  rm -f "$hr/calls"
  (cd "$hr" && echo "refs/heads/x $(git rev-parse HEAD) refs/heads/x 0000000000000000000000000000000000000000" \
    | env -u CLAUDECODE -u CODEX_THREAD_ID -u OPENCODE ${rmarks[@]+"${rmarks[@]}"} "$@" CLAUDE_CALLS="$hr/calls" PATH="$tmp/review-bin:$PATH" bash "$review") >"$tmp/out" 2>&1 && rc=0 || rc=$?
}
rcfg '[review]
reviewers = ["codex", "claude"]'
fakecodex 'echo "REVIEW_RESULT: PASS critical=0 required=0 uncertain=0"'
rmarks=(CLAUDECODE=1); rpush fix/e21; [ "$(who)" = "codex " ] || fail "E21: setup: codex did not review"
rsame; [ $rc = 0 ] && [ -z "$(who)" ] && grep -q "already reviewed" "$tmp/out" || { cat "$tmp/out" >&2; fail "E21: the PASS of codex was not reused by a claude author"; }
rmarks=(CODEX_THREAD_ID=t1); rsame; [ $rc = 0 ] && [ "$(who)" = "claude " ] || { cat "$tmp/out" >&2; fail "E22: the PASS of codex was reused by a codex author, or claude did not review"; }
rmarks=(CLAUDECODE=1); rsame; [ -z "$(who)" ] || fail "E22: a PASS of claude was not reused by a claude author?"
# the lines without a family (older ones) are not reused by an agent; a BLOCK blocks whoever wrote it
k=$(cut -d' ' -f1 "$hr/.git/review-kit/verdicts" | tail -n 1)
printf '%s PASS main 2026-01-01T00:00:00Z\n' "$k" > "$hr/.git/review-kit/verdicts"
rmarks=(CLAUDECODE=1); rsame; [ "$(who)" = "codex " ] || { cat "$tmp/out" >&2; fail "E22: a verdict without family was reused by an agent"; }
printf '%s BLOCK main 2026-01-01T00:00:00Z\n%s PASS main 2026-01-02T00:00:00Z codex\n' "$k" "$k" > "$hr/.git/review-kit/verdicts"
rmarks=(CODEX_THREAD_ID=t1); rsame; [ $rc = 1 ] && [ -z "$(who)" ] && grep -q "already reviewed with confirmed Critical" "$tmp/out" || { cat "$tmp/out" >&2; fail "R6: an old BLOCK without family did not block"; }
rm -rf "$hr/.codex"; hrg add -A; hrg commit -qm "no agents" --allow-empty
sed 's/run claude/run codex $*/' "$tmp/review-bin/claude" > "$tmp/review-bin/codex"; chmod +x "$tmp/review-bin/codex"
rcfg ''
# 97-verificacion-en-el-hook T1 (D-0061, D-0062): the hook runs [review] verify of the base and Semgrep before the reviewer
echo "▶ hook del kit: harness-review ejecuta la verificación y Semgrep antes del revisor (R1-R3 de 97-verificacion-en-el-hook)"
hrg checkout -q main; mkdir -p "$hr/scripts"
cat > "$hr/scripts/check.sh" <<'FAKE'
#!/usr/bin/env bash
g=$(git rev-parse --git-dir); echo ran >> "$g/verify.log"
[ -f "$g/verify.many" ] && seq 1 50 | sed 's/^/out /'
echo "last line of check"; exit "$(cat "$g/verify.rc" 2>/dev/null || echo 0)"
FAKE
chmod +x "$hr/scripts/check.sh"; hrg add -A; hrg commit -qm "fake check"
vcfg() {  # vcfg <extra [review] lines>: base config with the codex reviewer, the verification and the extra lines
  rcfg "[review]
reviewers = [\"codex\"]
$1"
}
vruns() { [ -f "$hr/.git/verify.log" ] && wc -l < "$hr/.git/verify.log" | tr -d ' ' || echo 0; }
vreset() { rm -f "$hr/.git/verify.log" "$hr/.git/verify.rc" "$hr/.git/verify.many" "$hr/.git/verif.copy" "$hr/.git/review-kit/verdicts"; }
fakecodex 'echo "REVIEW_RESULT: PASS critical=0 required=0 uncertain=0"; echo "verif=${REVIEW_KIT_VERIFICATION:-}" >> "$CLAUDE_CALLS"; [ -z "${REVIEW_KIT_VERIFICATION:-}" ] || cp "$REVIEW_KIT_VERIFICATION" "$(dirname "$CLAUDE_CALLS")/.git/verif.copy"'
sbin="$tmp/semgrep-bin"; mkdir -p "$sbin"   # a semgrep with a finding on the first line of a.txt, an added line
cat > "$sbin/semgrep" <<'FAKE'
#!/usr/bin/env python3
import json
print(json.dumps({"results": [{"path": "a.txt", "start": {"line": 1}, "end": {"line": 1}, "check_id": "rule1", "extra": {"severity": "ERROR", "message": "bad"}}]}))
FAKE
chmod +x "$sbin/semgrep"
nosemgrep="$tmp/nosemgrep-bin"; mkdir -p "$nosemgrep"; npath="$nosemgrep"   # a PATH without semgrep
for d in ${PATH//:/ }; do
  if [ -x "$d/semgrep" ]; then for f in "$d"/*; do [ -x "$f" ] && [ "${f##*/}" != semgrep ] && ln -sf "$f" "$nosemgrep/" || true; done
  else npath="$npath:$d"; fi
done
v="$hr/.git/review-kit/verification.md"
rmarks=(CLAUDECODE=1)
# E1, E15: the base has verify; the agent's push runs it from the repo root and the reviewer gets the file
vreset; vcfg 'verify = ["./scripts/check.sh"]'
rpath="$sbin:$tmp/review-bin:$PATH"; rpush fix/v1; rpath=""
[ $rc = 0 ] && [ "$(vruns)" = 1 ] || { cat "$tmp/out" >&2; fail "97 E1: the hook did not run ./scripts/check.sh once before the reviewer"; }
grep -q "verif=$v" "$hr/calls" && grep -q "./scripts/check.sh" "$hr/.git/verif.copy" && grep -q "exit 0" "$hr/.git/verif.copy" || { cat "$hr/calls" >&2; fail "97 E15: the reviewer did not get REVIEW_KIT_VERIFICATION with the result of check.sh"; }
# E10: a Semgrep finding on an added line appears in the file with the final line of semgrep_added.py
grep -q "a.txt:1 ERROR rule1" "$hr/.git/verif.copy" && grep -q "Semgrep: 1 finding(s) on added lines" "$hr/.git/verif.copy" || { cat "$hr/.git/verif.copy" >&2; fail "97 E10: the Semgrep finding is not in the results file"; }
# E2: the branch changes verify to true: the base's one is used
vreset; rbcfg='[review]
reviewers = ["codex"]
verify = ["true"]'; rpush fix/v2; rbcfg=""
[ $rc = 0 ] && [ "$(vruns)" = 1 ] || { cat "$tmp/out" >&2; fail "97 E2: the verify of the branch was used instead of the base's"; }
# E3: two commands, in order, each with its result
vreset; vcfg 'verify = ["echo first; echo x >> .git/verify.log", "echo second"]'; rpush fix/v3
grep -q "echo first" "$hr/.git/verif.copy" && grep -q "echo second" "$hr/.git/verif.copy" && [ "$(grep -n 'echo first' "$hr/.git/verif.copy" | head -1 | cut -d: -f1)" -lt "$(grep -n 'echo second' "$hr/.git/verif.copy" | head -1 | cut -d: -f1)" ] || { cat "$hr/.git/verif.copy" >&2; fail "97 E3: the two commands were not run in order with their results"; }
# E4: without the key nothing runs and the reviewer gets no file
vreset; vcfg ''; rpath="$sbin:$tmp/review-bin:$PATH"; rpush fix/v4; rpath=""
[ $rc = 0 ] && grep -q "verif=$" "$hr/calls" && [ ! -f "$hr/.git/verif.copy" ] || { cat "$hr/calls" >&2; fail "97 E4: without verify the hook ran something or passed a file"; }
# E5: a person's push runs nothing
vreset; vcfg 'verify = ["./scripts/check.sh"]'; rmarks=(); rpush fix/v5 SKIP_CLAUDE_REVIEW=0; rmarks=(CLAUDECODE=1)
[ "$(vruns)" = 0 ] && [ -z "$(who)" ] || fail "97 E5: a person's push ran the verification"
# E7: red: the message, the last 40 lines, exit 1, no reviewer, no verdict
vreset; echo 1 > "$hr/.git/verify.rc"; touch "$hr/.git/verify.many"; vcfg 'verify = ["./scripts/check.sh"]'; rpush fix/v7
[ $rc = 1 ] && [ -z "$(who)" ] && grep -q "review-kit: verificación en rojo: ./scripts/check.sh (exit 1)" "$tmp/out" && grep -qx "last line of check" "$tmp/out" && grep -qx "out 12" "$tmp/out" && ! grep -qx "out 10" "$tmp/out" && [ ! -s "$hr/.git/review-kit/verdicts" ] || { cat "$tmp/out" >&2; fail "97 E7: a red verification did not block with the command, the exit code and the last 40 lines"; }
# E9: green: goes on with the review
vreset; vcfg 'verify = ["./scripts/check.sh"]'; rpush fix/v9
[ $rc = 0 ] && [ "$(who)" = "codex " ] || { cat "$tmp/out" >&2; fail "97 E9: a green verification did not go on with the review"; }
# E6: a verdict for this diff is reused without verifying
rm -f "$hr/.git/verify.log"; rsame; [ $rc = 0 ] && [ -z "$(who)" ] && [ "$(vruns)" = 0 ] && grep -q "already reviewed" "$tmp/out" || { cat "$tmp/out" >&2; fail "97 E6: the saved verdict was not reused before verifying"; }
# E8: a command over the time limit blocks too (the copy of the kit has a 1 s limit)
grep -q "^TIMEOUT = 600" skills/review-prepush/scripts/verify.py || fail "97 E8: the limit is not 600 s"
kc="$tmp/kit-copy"; rm -rf "$kc"; mkdir -p "$kc"; cp -r skills adapters "$kc/" 2>/dev/null; sed -i 's/^TIMEOUT = 600/TIMEOUT = 1/' "$kc/skills/review-prepush/scripts/verify.py"
vreset; vcfg 'verify = ["sleep 30"]'; review="$kc/skills/review-prepush/scripts/harness-review.sh"; rpush fix/v8; review="$PWD/skills/review-prepush/scripts/harness-review.sh"
[ $rc = 1 ] && [ -z "$(who)" ] && grep -q "verificación en rojo: sleep 30 (timeout 1 s)" "$tmp/out" || { cat "$tmp/out" >&2; fail "97 E8: a command over the time limit did not block"; }
# E11: Semgrep not installed: the file says so and the push goes on
vreset; vcfg 'verify = ["true"]'; rpath="$tmp/review-bin:$npath"; rpush fix/v11; rpath=""
[ $rc = 0 ] && grep -q "Semgrep: no disponible" "$hr/.git/verif.copy" || { cat "$tmp/out" >&2; fail "97 E11: without Semgrep the file does not say so or the push did not go on"; }
# E12: semgrep = false: not run, and the file says so
vreset; vcfg 'verify = ["true"]
semgrep = false'; rpath="$sbin:$tmp/review-bin:$PATH"; rpush fix/v12; rpath=""
[ $rc = 0 ] && grep -q "semgrep = false" "$hr/.git/verif.copy" && ! grep -q "rule1" "$hr/.git/verif.copy" || { cat "$hr/.git/verif.copy" >&2; fail "97 E12: [review] semgrep = false did not skip Semgrep and say so"; }
# debtector (D-0063): the fake of the debtector_diff.py tests, in a directory of its own
dbin="$tmp/debtector-hook-bin"; mkdir -p "$dbin"
cat > "$dbin/debtector" <<'FAKE'
#!/usr/bin/env python3
import os, sys
here = os.path.dirname(os.path.abspath(sys.argv[0]))
print(" ".join(sys.argv[1:]), file=open(here + "/args", "w"))
sys.stdout.write(open(here + "/result.json").read())
sys.exit(int(open(here + "/rc").read()))
FAKE
chmod +x "$dbin/debtector"
dreset() { rm -f "$dbin/args"; printf '%s' "$1" > "$dbin/rc"; printf '%s' "$2" > "$dbin/result.json"; vreset; }
cyc='{"new_cycles":[["a.py","b.py"]]}'
# test_E8: the base has debtector = true: the file gets the section with the output of debtector_diff.py
dreset 0 "$cyc"; vcfg 'verify = ["true"]
debtector = true'; rpath="$dbin:$tmp/review-bin:$PATH"; rpush fix/d8; rpath=""
[ $rc = 0 ] && grep -q "^## debtector (architecture)" "$hr/.git/verif.copy" && grep -q "^cycle a.py → b.py → a.py" "$hr/.git/verif.copy" \
  && grep -q "^debtector: 1 new or worse; 0 resolved" "$hr/.git/verif.copy" || { cat "$hr/.git/verif.copy" >&2; fail "98 E8: the results file has no debtector section with the script output"; }
# test_E9: without the key it does not run and the file has no section
dreset 0 "$cyc"; vcfg 'verify = ["true"]'; rpath="$dbin:$tmp/review-bin:$PATH"; rpush fix/d9; rpath=""
[ $rc = 0 ] && [ ! -e "$dbin/args" ] && ! grep -q "debtector" "$hr/.git/verif.copy" || { cat "$hr/.git/verif.copy" >&2; fail "98 E9: without the key debtector ran or the file mentions it"; }
# test_E10: the branch sets debtector = true and the base does not: it is read from the base
dreset 0 "$cyc"; vcfg 'verify = ["true"]'; rbcfg='[review]
reviewers = ["codex"]
verify = ["true"]
debtector = true'; rpath="$dbin:$tmp/review-bin:$PATH"; rpush fix/d10; rpath=""; rbcfg=""
[ $rc = 0 ] && [ ! -e "$dbin/args" ] && ! grep -q "debtector" "$hr/.git/verif.copy" || { cat "$hr/.git/verif.copy" >&2; fail "98 E10: the debtector key of the branch was used instead of the base's"; }
# test_E11: an invalid value: the message in English, no reviewer, no file
dreset 0 "$cyc"; vcfg 'verify = ["true"]
debtector = "yes"'; rpath="$dbin:$tmp/review-bin:$PATH"; rpush fix/d11; rpath=""
[ -z "$(who)" ] && [ ! -e "$dbin/args" ] \
  && grep -qx "review-kit: invalid .harness-config.toml on the base branch: \[review\] debtector must be true or false" "$tmp/out" || { cat "$tmp/out" >&2; fail "98 E11: debtector = \"yes\" was not rejected with the English message"; }
# test_E12: debtector not installed: the file says so and the push goes on
dreset 0 "$cyc"; vcfg 'verify = ["true"]
debtector = true'; rpath="$tmp/review-bin:$npath"; rpush fix/d12; rpath=""
[ $rc = 0 ] && [ "$(who)" = "codex " ] && grep -q "^debtector: not available (.*debtector is not on PATH" "$hr/.git/verif.copy" || { cat "$tmp/out" "$hr/.git/verif.copy" >&2; fail "98 E12: without debtector the file does not say so or the push did not go on"; }
# test_E13: debtector would block its CI job: the push goes on and the reviewer gets the same output
dreset 1 "$cyc"; vcfg 'verify = ["true"]
debtector = true'; rpath="$dbin:$tmp/review-bin:$PATH"; rpush fix/d13; rpath=""
[ $rc = 0 ] && [ "$(who)" = "codex " ] && grep -q "; would block its CI job" "$hr/.git/verif.copy" || { cat "$tmp/out" "$hr/.git/verif.copy" >&2; fail "98 E13: a would-block count stopped the push or did not reach the reviewer"; }
rcfg ''; vreset
sed 's/run claude/run codex $*/' "$tmp/review-bin/claude" > "$tmp/review-bin/codex"; chmod +x "$tmp/review-bin/codex"
python3 - <<'EOF2' || fail "E3: harness-review is not declared in .pre-commit-hooks.yaml"
import sys, yaml
from pathlib import Path
hook = {h["id"]: h for h in yaml.safe_load(Path(".pre-commit-hooks.yaml").read_text())}.get("harness-review")
bad = []
if not hook: bad.append("falta el hook harness-review")
else:
    if hook.get("language") != "script": bad.append("harness-review debe ser language: script")
    if hook.get("stages") != ["pre-push"]: bad.append("harness-review debe tener solo stages: [pre-push]")
    if hook.get("pass_filenames") is not False or hook.get("always_run") is not True: bad.append("harness-review: pass_filenames false y always_run true")
    entry = Path(hook.get("entry", "-"))
    if not entry.is_file() or not entry.stat().st_mode & 0o111: bad.append(f"el entry {entry} no existe o no es ejecutable")
for b in bad: print(b, file=sys.stderr)
sys.exit(1 if bad else 0)
EOF2
python3 - "$cfg/.pre-commit-config.yaml" <<'EOF2' || fail "E3: the template does not declare harness-gate, harness-context and harness-review in the same repo and rev"
import sys, yaml
repos = [r for r in yaml.safe_load(open(sys.argv[1]))["repos"] if r["repo"] == "https://github.com/aitormf/agent-skills"]
ids = {h["id"] for r in repos for h in r["hooks"]}
sys.exit(0 if len(repos) == 1 and {"harness-gate", "harness-context", "harness-review"} <= ids else 1)
EOF2
grep -q "pre-push" "$cfg/.pre-commit-config.yaml" || fail "E3: the template does not install the pre-push hook"
if [ ${#pc[@]} -gt 0 ]; then
  prr() { rm -f "$hr/calls"; rc=0; (cd "$hr" && env -u CLAUDECODE -u CODEX_THREAD_ID -u OPENCODE CLAUDECODE=1 CLAUDE_CALLS="$hr/calls" PATH="$tmp/review-bin:$PATH" "${pc[@]}" try-repo "$OLDPWD" harness-review --hook-stage pre-push --from-ref main --to-ref HEAD </dev/null) >"$tmp/out" 2>&1 || rc=$?; calls=$( (cat "$hr/calls" 2>/dev/null || true) | grep -c run || true); }
  hrg checkout -q -B 42-cancelar/T9 main; echo x > "$hr/a.txt"; hrg add -A; hrg commit -qm "feat: a"
  prr; [ $rc = 1 ] && [ "$calls" = 0 ] && grep -q "gate en rojo" "$tmp/out" || { cat "$tmp/out" >&2; fail "E3: harness-review through pre-commit did not block on a red gate"; }
  hrg checkout -q -B fix/errata main; echo x > "$hr/a.txt"; hrg add -A; hrg commit -qm "feat: a"
  prr; [ $rc = 0 ] && [ "$calls" = 1 ] || { cat "$tmp/out" >&2; fail "E3: harness-review through pre-commit did not launch the reviewer on a green gate"; }
fi
fi
echo "▶ gate: el tamaño no avisa ni bloquea (R2, E6 de tareas-por-objetivo, D-0059)"
lines() { seq 1 "$1" | sed 's/^/x = /'; }
ag checkout -q -B 42-cancelar/T4 main; lines 450 > "$ar/big.py"; ag add -A; ag commit -qm "feat(T4): big"
agate; [ $rc = 0 ] && ! grep -q "líneas\|parte la tarea" "$tmp/out" || { cat "$tmp/out" >&2; fail "E6: 450 lines did not exit 0 without a size warning"; }
echo "▶ gate: la rama de una tarea no toca ficheros de control (R7, T4 de control-del-flujo)"
for f in .pre-commit-config.yaml .github/workflows/ci.yml .claude/settings.json scripts/check.sh; do
  ag checkout -q -B 42-cancelar/T4 main; mkdir -p "$ar/$(dirname "$f")"; echo x >> "$ar/$f"; ag add -A; ag commit -qm "feat(T4): $f"
  agate || true; [ $rc = 1 ] && grep -q "una tarea no cambia el arnés: va en su propia PR, revisada por CODEOWNERS" "$tmp/out" && grep -q "$f" "$tmp/out" || fail "E27: a task branch touching $f did not exit 1 with the message"
done
hc="$ar/.harness-config.toml"
ag checkout -q main; printf '[gate.control]\nadd = ["deploy/**"]\n' > "$hc"; ag add -A; ag commit -qm "control list"
ag checkout -q -B 42-cancelar/T4 main; : > "$hc"; mkdir -p "$ar/deploy"; echo x > "$ar/deploy/run.sh"; ag add -A; ag commit -qm "feat(T4): quita el patron"
agate || true; [ $rc = 1 ] && grep -q "deploy/run.sh" "$tmp/out" && grep -q ".harness-config.toml" "$tmp/out" || fail "E28: a branch removing a pattern from the control list escaped the list of the base"
ag checkout -q -B 42-cancelar/T4 main; printf '[gate.control]\nadd = ["deploy/**", "src/**"]\n' > "$hc"; ag add -A; ag commit -qm "feat(T4): añade patron"
agate || true; [ $rc = 1 ] && grep -q ".harness-config.toml" "$tmp/out" || fail "E28: a branch changing the control list did not exit 1"
ag checkout -q -B 42-cancelar/T4 main; echo x > "$ar/ok.py"; ag add -A; ag commit -qm "feat(T4): ok"
agate; [ $rc = 0 ] || fail "E27: a task branch with no control file did not exit 0"
ag checkout -q main; printf '[gate.control]\nadd = ["deploy/**"]\nremove = ["scripts/check.sh", ".harness-config.toml"]\n' > "$hc"; ag add -A; ag commit -qm "control list sin check.sh"
ag checkout -q -B 42-cancelar/T4 main; mkdir -p "$ar/scripts"; echo x >> "$ar/scripts/check.sh"; ag add -A; ag commit -qm "feat(T4): toca check.sh"
agate; [ $rc = 0 ] || fail "R7: a default pattern removed in the base .harness-config.toml still blocked the branch"
ag checkout -q -B 42-cancelar/T4 main; mkdir -p "$ar/.github"; echo x > "$ar/.github/ci.yml"; echo '# x' >> "$hc"; ag add -A; ag commit -qm "feat(T4): toca .github y la config"
agate || true; [ $rc = 1 ] && grep -q ".github/ci.yml" "$tmp/out" && grep -q ".harness-config.toml" "$tmp/out" || fail "R7: remove dropped more than its pattern, or the config stopped being control"
ag checkout -q main; printf '[gate.control]\nremove = "scripts/check.sh"\n' > "$hc"; ag add -A; ag commit -qm "config rota"
ag checkout -q -B 42-cancelar/T4 main; echo x > "$ar/ok.py"; ag add -A; ag commit -qm "feat(T4): ok"
agate || true; [ $rc = 2 ] && grep -q "no puedo comprobar: .harness-config.toml de la rama base no es válido" "$tmp/out" || fail "R7: an invalid .harness-config.toml in the base did not exit 2"
ag checkout -q main; git -C "$ar" rm -q "$hc"; ag commit -qm "sin config"
echo "▶ gate --context: la sesión de Claude Code recibe la rama, la tarea y las reglas (R5, T6 de control-del-flujo)"
cx="$tmp/ctx"; mkdir -p "$cx/docs/changes/42-cancelar/tasks"; git -C "$cx" init -q -b main
cg() { git -C "$cx" -c user.name=t -c user.email=t@t "$@"; }
cgate() { rc=0; (cd "$cx" && python3 "$gate" --context) >"$tmp/out" 2>&1 || rc=$?; return 0; }
printf '# c\n  E1: reembolso parcial devuelve el importe\n  E2: sin pedido falla\n' > "$cx/docs/changes/42-cancelar/README.md"
printf -- '---\nid: T3\ntitle: Reembolso parcial\nstatus: todo\ndepends_on: []\nexamples: [E1, E2]\nverification: scripts/check.sh\n---\n**Propósito:** devolver una parte del pedido.\n' > "$cx/docs/changes/42-cancelar/tasks/T3-reembolso.md"
echo base > "$cx/README.md"; cg add -A; cg commit -qm base
cg checkout -qb 42-cancelar/T3
cgate; [ $rc = 0 ] && grep -q "42-cancelar/T3" "$tmp/out" && grep -q "Reembolso parcial" "$tmp/out" && grep -q "devolver una parte del pedido" "$tmp/out" \
  && grep -q "E1: reembolso parcial devuelve el importe" "$tmp/out" && grep -q "E2: sin pedido falla" "$tmp/out" && grep -q "scripts/check.sh" "$tmp/out" \
  && grep -q "Reglas del flujo" "$tmp/out" || fail "E19: the context of a task branch lacks the branch, the task, its examples, its verification or the rules"
cg checkout -q main
cgate; [ $rc = 0 ] && grep -q "Reglas del flujo" "$tmp/out" && ! grep -q "Reembolso parcial" "$tmp/out" || fail "E20: the context of main is not only the rules"
cg checkout -qb fix/errata
cgate; [ $rc = 0 ] && grep -q "Reglas del flujo" "$tmp/out" && ! grep -q "Reembolso parcial" "$tmp/out" || fail "E20: the context of a branch without a task is not only the rules"
cg checkout -qb 42-cancelar/T9
cgate; [ $rc = 0 ] && grep -q "Reglas del flujo" "$tmp/out" && grep -q "la tarea T9 no existe en docs/changes/42-cancelar/" "$tmp/out" || fail "E21: a task branch without its file did not give the rules and the warning with exit 0"
python3 - <<'EOF2' || fail "E19: harness-context or the SessionStart hook of the template are not declared"
import json, sys, yaml
from pathlib import Path
hook = {h["id"]: h for h in yaml.safe_load(Path(".pre-commit-hooks.yaml").read_text())}.get("harness-context")
bad = []
if not hook: bad.append("falta el hook harness-context")
else:
    if hook.get("stages") != ["manual"]: bad.append("harness-context debe tener solo stages: [manual]")
    if hook.get("verbose") is not True: bad.append("harness-context debe ser verbose: true")
    if hook.get("pass_filenames") is not False or hook.get("always_run") is not True: bad.append("harness-context: pass_filenames false y always_run true")
    if "--context" not in (hook.get("args", []) + hook.get("entry", "").split()): bad.append("harness-context debe llamar al gate con --context")
settings = json.loads(Path("skills/setup-guardrails-python/assets/files/.claude/settings.json").read_text())
start = settings["hooks"].get("SessionStart", [])
if not any(e.get("matcher") == "startup|resume|compact" and any(" run harness-context --hook-stage manual" in h["command"] for h in e["hooks"]) for e in start):
    bad.append("falta el SessionStart startup|resume|compact con harness-context")
for b in bad: print(b, file=sys.stderr)
sys.exit(1 if bad else 0)
EOF2
echo "▶ hook Stop: no termina el turno con el gate en rojo, salvo a la segunda parada (R6, T7 de control-del-flujo)"
stop="$PWD/skills/setup-guardrails-python/assets/files/.claude/hooks/harness-gate-on-stop.sh"
sb="$tmp/stopbin"; mkdir -p "$sb"
printf '#!/usr/bin/%s bash\necho "$*" > "%s/stop.args"\nexec python3 "%s"\n' env "$tmp" "$gate" > "$sb/prek"; chmod +x "$sb/prek"
nb="$tmp/nobin"; mkdir -p "$nb"; for t in jq cat mktemp rm; do ln -s "$(command -v $t)" "$nb/$t"; done
stopit() { rc=0; (cd "$ar" && printf '%s' "$1" | CLAUDE_PROJECT_DIR="$ar" PATH="${2:-$sb:$PATH}" /bin/bash "$stop") >"$tmp/out" 2>&1 || rc=$?; return 0; }
ag checkout -q -B 42-cancelar/T3 main; echo 'x = 2' > "$ar/a.py"; ag add -A; ag commit -qm "feat(T3): a"
stopit '{"stop_hook_active": false}'
[ $rc = 2 ] && grep -q "PROBLEM" "$tmp/out" && grep -q "^run harness-gate --hook-stage manual$" "$tmp/stop.args" || fail "E22: the Stop hook did not exit 2 with the message of the gate on a red gate"
stopit '{"stop_hook_active": true}'
[ $rc = 0 ] && grep -q "PROBLEM" "$tmp/out" && grep -q "sigue en rojo" "$tmp/out" || fail "E23: the second Stop in a row did not let the agent finish warning that the gate is still red"
ag checkout -q -B fix/errata main
stopit '{"stop_hook_active": false}'
[ $rc = 0 ] && ! grep -q "PROBLEM" "$tmp/out" || fail "E24: the Stop hook blocked a branch without a task"
ag checkout -q 42-cancelar/T3
stopit '{"stop_hook_active": false}' "$nb"
[ $rc = 0 ] && grep -q "ni prek ni pre-commit" "$tmp/out" || fail "E22: with no prek nor pre-commit the Stop hook trapped the agent or stayed silent"
python3 - <<'EOF2' || fail "E22: the Stop hook is not declared in the settings of the template next to check-on-stop.sh"
import json, sys
from pathlib import Path
stop = json.loads(Path("skills/setup-guardrails-python/assets/files/.claude/settings.json").read_text())["hooks"]["Stop"]
cmds = [h["command"] for e in stop for h in e["hooks"]]
sys.exit(0 if any("check-on-stop.sh" in c for c in cmds) and any("harness-gate-on-stop.sh" in c for c in cmds) else 1)
EOF2
echo "▶ requisitos del proyecto documentados: branch protection, CODEOWNERS e identidad del agente (S1, T8 de control-del-flujo)"
for f in skills/setup-guardrails-python/SKILL.md README.md; do
  for t in "harness-gate" "Require review from Code Owners" "CODEOWNERS" ".harness-config.toml" "admin" "fine-grained"; do
    grep -qi -- "$t" "$f" || { echo "S1: $f no menciona '$t'" >&2; exit 1; }
  done
done
echo "▶ setup-guardrails-python: el .harness-config.toml que genera trae [review] verify (R5 de 97-verificacion-en-el-hook, D-0061)"
python3 - <<'EOF2' || fail "97 E16: the .harness-config.toml of setup-guardrails-python does not have [review] verify = [\"./scripts/check.sh\"], or the skill does not explain it"
import sys, tomllib
from pathlib import Path
cfg = tomllib.loads(Path("skills/setup-guardrails-python/assets/files/.harness-config.toml").read_text())
skill = Path("skills/setup-guardrails-python/SKILL.md").read_text()
sys.exit(0 if cfg.get("review", {}).get("verify") == ["./scripts/check.sh"] and "verify" in skill and "reviewers" in skill else 1)
EOF2
echo "▶ los agentes no se saltan los hooks del push: Claude Code, Codex y OpenCode (E23 a E25, T6 de review-cruzada)"
tpl=skills/setup-guardrails-python/assets/files
python3 - "$tpl" <<'EOF2' || fail "E23: the Claude Code hook does not deny the ways of skipping the hooks of a push or commit (or denies a normal one)"
import json, subprocess, sys
hook = f"{sys.argv[1]}/.claude/hooks/deny_skip_hooks.py"
def decision(cmd):
    p = subprocess.run([sys.executable, hook], input=json.dumps({"tool_input": {"command": cmd}}), capture_output=True, text=True)
    return json.loads(p.stdout)["hookSpecificOutput"]["permissionDecision"] if p.stdout.strip() else ""
bad = ["git push --no-verify", "git push origin main --no-verify", "git commit --no-verify -m x", "git commit -n -m x", "git commit -nm x",
       "SKIP=harness-review git push", "SKIP=a,b git commit -m x", "git -c core.hooksPath=/dev/null push", "git -C . -c core.hooksPath=/dev/null commit -m x",
       "SKIP_CLAUDE_REVIEW=1 git push", "env SKIP_CLAUDE_REVIEW=1 git push origin main", "git status && git push --no-verify", "git add . ; SKIP=x git commit -m y"]
good = ["git push origin main", "git push -n", "git push --dry-run origin main", "git commit -m 'fix --no-verify docs'", "git -C sub push", "git log -n 3 && git push", "git status"]
fails = [c for c in bad if decision(c) != "deny"] + [c for c in good if decision(c)]
sys.exit(f"E23: {fails}" if fails else 0)
EOF2
python3 -c 'import json,sys; s=json.load(open(sys.argv[1]+"/.claude/settings.json"))["hooks"]["PreToolUse"]; sys.exit(0 if any("deny_skip_hooks.py" in h["command"] for e in s for h in e["hooks"]) else 1)' "$tpl" || fail "E23: deny_skip_hooks.py is not a PreToolUse hook of the template"
if command -v codex >/dev/null; then
  for c in "git push --no-verify" "git push origin --no-verify" "git commit --no-verify -m x"; do
    codex execpolicy check --rules "$tpl/.codex/rules/guardrails.rules" -- $c | grep -q '"forbidden"' || fail "E24: Codex does not forbid: $c"
  done
  [ "$(codex execpolicy check --rules "$tpl/.codex/rules/guardrails.rules" -- git push origin main)" = '{"matchedRules":[]}' ] || fail "E24: Codex matches a normal push"
else
  echo "  (codex no está instalado: se omite E24)"
fi
python3 - "$tpl/opencode.json" <<'EOF2' || fail "E25: opencode.json does not deny --no-verify in git push and git commit"
import json, sys
b = json.load(open(sys.argv[1]))["permission"]["bash"]
sys.exit(0 if b.get("git push *--no-verify*") == "deny" and b.get("git commit *--no-verify*") == "deny" else 1)
EOF2
echo "▶ docs de harness-review"
# T8: los textos clave existen y nadie manda copiar el pre-push antiguo
grep -q "0.10.0: review cruzada" docs/actualizar.md && grep -q "deny_skip_hooks.py" docs/actualizar.md && grep -q "\.git/hooks/pre-push" docs/actualizar.md || { echo "✘ docs/actualizar.md: falta la sección 0.10.0"; exit 1; }
grep -q "harness-review" README.md docs/review/README.md skills/review-prepush/SKILL.md || { echo "✘ falta harness-review en la documentación"; exit 1; }
for f in docs/review/README.md skills/setup-guardrails-python/SKILL.md docs/actualizar.md; do grep -q "\[review\]" "$f" || { echo "✘ $f: falta [review]"; exit 1; }; done
if grep -rIn "review-prepush/assets/pre-push\|<skill>/assets/pre-push" README.md docs skills --exclude-dir=changes --exclude-dir=decisions; then echo "✘ referencia al pre-push copiado"; exit 1; fi
echo "▶ review: TODO sin ticket (review_facts.py, R1, E1-E5 de 95-hechos-de-la-review, D-0057)"
rf="$PWD/skills/review-context/scripts/review_facts.py"
fr="$tmp/facts"; git init -q -b main "$fr"
gf() { git -C "$fr" -c user.name=t -c user.email=t@t "$@"; }
mkdir -p "$fr/src"; printf 'a\nb\n// TODO: old one\nc\n' > "$fr/src/old.js"; echo base > "$fr/README.md"; gf add -A; gf commit -qm base
gf checkout -qb feat
{ for i in 1 2 3 4 5 6 7 8 9 10 11; do echo "line $i"; done; echo "// TODO: cache invoices in memory"; } > "$fr/src/invoices.js"
printf 'a\nb\n// TODO: old one\nc\nd\n' > "$fr/src/old.js"
printf '# TODO(#123): x\n// FIXME ABC-45: y\n// HACK: see https://example.com/issues/9\n' > "$fr/src/ticketed.py"
printf 'todos = []\nfixmeCount = 1\n' > "$fr/src/words.py"
printf 'New TODO/FIXME without a ticket\n' > "$fr/notes.md"
printf '# TODO: from the lockfile\n' > "$fr/uv.lock"
printf '# XXX: soon gone\n' > "$fr/src/gone.py"
gf add -A; gf commit -qm c
gf rm -q src/gone.py; gf commit -qm rm
printf '// FIXME(ABC-45): y\n' > "$fr/src/ticketed2.py"; gf add -A; gf commit -qm t2
gf config diff.noprefix true; gf config color.ui always   # the user's git config must not hide the TODOs
facts() { (cd "$fr" && python3 "$rf" main) > "$tmp/facts.all" 2>&1 || { cat "$tmp/facts.all" >&2; echo "review_facts.py failed" >&2; exit 1; }; sed -n '/^TODO sin ticket:/,$p' "$tmp/facts.all" > "$tmp/facts.out"; }   # only its section: the other facts name the files (T3)
facts
grep -q "^src/invoices.js:12\$" "$tmp/facts.out" || { cat "$tmp/facts.out" >&2; echo "E1: the added TODO is not listed as src/invoices.js:12" >&2; exit 1; }
grep -q "ticketed.py" "$tmp/facts.out" && { echo "E2: a TODO with a ticket or a URL was listed" >&2; exit 1; }
grep -q "ticketed2.py" "$tmp/facts.out" && { echo "E2: a FIXME(<ticket>) was listed" >&2; exit 1; }
grep -q "old.js" "$tmp/facts.out" && { echo "E3: a TODO that was already in the base was listed" >&2; exit 1; }
grep -q "words.py\|notes.md" "$tmp/facts.out" && { echo "E4: a word that is not a TODO comment was listed" >&2; exit 1; }
grep -q "uv.lock\|gone.py" "$tmp/facts.out" && { echo "E5: a TODO in a lockfile or a deleted file was listed" >&2; exit 1; }
[ "$(grep -c '^[^ ]*:[0-9]*$' "$tmp/facts.out")" = 1 ] || { cat "$tmp/facts.out" >&2; echo "E1: expected exactly one TODO location" >&2; exit 1; }

echo "▶ review: el Nit de TODO sin ticket (R2, E6-E7 de 95-hechos-de-la-review, D-0057)"
python3 - <<'EOF2' || { echo "E6/E7: review-prepush or review-report do not say how the TODO Nit is written (D-0057)" >&2; exit 1; }
import re
from pathlib import Path
pre = Path("skills/review-prepush/SKILL.md").read_text(encoding="utf-8")
rep = Path("skills/review-report/SKILL.md").read_text(encoding="utf-8")
bad = []
def sec(t, h):  # a "## ..." section up to the next one
    m = re.search(rf"^## {h}.*?(?=^## |\Z)", t, re.S | re.M)
    return m.group(0) if m else ""
step5 = sec(pre, "Step 5")
for name, ok in {
    "review-prepush runs review_facts.py": "review_facts.py" in pre,
    "E6 Step 5: one Nit with the locations of the script": bool(re.search(r"one (single )?Nit", step5)) and "locations" in step5 and "without a ticket" in step5,
    "E6 Step 5: outside Max Nits": "outside" in step5 and "Max Nits" in step5,
    "E6 Step 4: they do not go through the verifier": "not" in sec(pre, "Step 4") and "TODO" in sec(pre, "Step 4"),
    "E6 Step 3: the reviewer does not report them again": bool(re.search(r"TODO.*(do not|not) (report|repeat)|(do not|not) (report|repeat).*TODO", sec(pre, "Step 3"), re.S | re.I)),
    "E7 Step 5: no Nit if the script lists none": bool(re.search(r"(lists none|no TODO|ninguno|none)", step5)) and "no Nit" in step5,
    "review-report: exception to the Nit limit and the verifier": "D-0057" in rep and "Max Nits" in rep.split("D-0057")[0][-900:] + rep.split("D-0057")[1][:900],
}.items():
    if not ok: bad.append(name)
if bad: print("\n".join(bad)); raise SystemExit(1)
EOF2
echo "▶ review: review-prepush reúne los hechos con una llamada al script (R4, E14 de 95-hechos-de-la-review, D-0057)"
python3 - <<'EOF2' || { echo "E14: steps 1 and 2 of review-prepush do not gather the facts with review_facts.py" >&2; exit 1; }
import re
from pathlib import Path
pre = Path("skills/review-prepush/SKILL.md").read_text(encoding="utf-8")
def sec(h):  # a "## ..." section up to the next one
    m = re.search(rf"^## {h}.*?(?=^## |\Z)", pre, re.S | re.M)
    return m.group(0) if m else ""
s1, s2, s3 = sec("Step 1"), sec("Step 2"), sec("Step 3")
both = s1 + s2
bad = [name for name, ok in {
    "one call to review_facts.py in steps 1 and 2": both.count("review_facts.py") == 1,
    "no git command list (rev-parse, log, diff --stat)": not re.search(r"git (rev-parse|log|diff|symbolic-ref)", both),
    "no direct call to task_done.py --audit": "task_done.py" not in both,
    "the script output goes as is in the brief of Step 3": bool(re.search(r"(as is|verbatim|unchanged)", s3)) and "review_facts.py" in s3,
    "stops with OK on 'sin cambios frente a'": "sin cambios frente a" in s1 and "OK" in s1,
    "keeps the AGENTS.md verification commands and Semgrep": "review-context` §2" in s2 and "Semgrep" in s2,
    "keeps reading the task file, README, spec.md and plan.md": all(w in both for w in ("README", "spec.md", "plan.md")),
    "keeps the audit reading (exit 3, no comprobada, Test protection: not checked)": all(w in both for w in ("exit 3", "auditoría: no comprobada", "Test protection: not checked")),
    "keeps the D-0057 rule for the TODO": "D-0057" in both,
}.items() if not ok]
if bad: print("\n".join(bad)); raise SystemExit(1)
EOF2
echo "▶ review: base, rama, log, diff y estado (review_facts.py, R3, E9 E10 E12 de 95-hechos-de-la-review, D-0057)"
gf config log.showSignature true; gf config log.decorate full; gf config format.pretty short; gf config status.short true; gf config diff.mnemonicPrefix true
(cd "$fr" && python3 "$rf") > "$tmp/facts.out" 2>&1 || { cat "$tmp/facts.out" >&2; echo "E12: review_facts.py failed without an argument" >&2; exit 1; }
grep -q "^base: main\$" "$tmp/facts.out" || { cat "$tmp/facts.out" >&2; echo "E12: the base was not resolved to main" >&2; exit 1; }
grep -q "^rama: feat\$" "$tmp/facts.out" || { cat "$tmp/facts.out" >&2; echo "R3: the branch is not printed" >&2; exit 1; }
grep -q "^[0-9a-f]\{7,\} base\$" "$tmp/facts.out" && { echo "R3: the log lists a commit of the base" >&2; exit 1; }
grep -q "^[0-9a-f]\{7,\} t2\$" "$tmp/facts.out" || { cat "$tmp/facts.out" >&2; echo "R3: the log of base..HEAD is missing or changed by the user's git config" >&2; exit 1; }
grep -q "src/invoices.js *| *12" "$tmp/facts.out" || { cat "$tmp/facts.out" >&2; echo "R3: the diff --stat is missing" >&2; exit 1; }
grep -q "^src/invoices.js:12\$" "$tmp/facts.out" || { echo "R1: the TODO section was lost" >&2; exit 1; }
grep -q "sin commit" "$tmp/facts.out" && { echo "E10: warned about uncommitted changes in a clean tree" >&2; exit 1; }
printf 'x\n' >> "$fr/README.md"
(cd "$fr" && python3 "$rf" main) > "$tmp/facts.out" 2>&1 || { echo "E10: failed with uncommitted changes" >&2; exit 1; }
grep -q "los cambios sin commit no se revisan ni se suben" "$tmp/facts.out" || { cat "$tmp/facts.out" >&2; echo "E10: no warning about uncommitted changes" >&2; exit 1; }
gf checkout -q -- README.md
gf checkout -q main
rc=0; (cd "$fr" && python3 "$rf" main) > "$tmp/facts.out" 2>&1 || rc=$?
[ "$rc" = 0 ] && grep -q "^sin cambios frente a main\$" "$tmp/facts.out" || { cat "$tmp/facts.out" >&2; echo "E9: a branch with no commits ahead did not say so with exit 0" >&2; exit 1; }
gf checkout -q feat
# E12: the base of the Code review section of AGENTS.md, and origin/<base> when it exists
fo="$tmp/facts-origin.git"; fc="$tmp/facts-clone"
git init -q --bare -b trunk "$fo"; git clone -q "$fo" "$fc" 2>/dev/null
gc2() { git -C "$fc" -c user.name=t -c user.email=t@t "$@"; }
echo a > "$fc/a"; gc2 add -A; gc2 commit -qm one; gc2 push -q origin HEAD:trunk; gc2 remote set-head origin trunk >/dev/null 2>&1 || true
gc2 checkout -qb work; echo b > "$fc/b"; gc2 add -A; gc2 commit -qm two
(cd "$fc" && python3 "$rf") > "$tmp/facts.out" 2>&1 || { cat "$tmp/facts.out" >&2; echo "E12: failed in a clone" >&2; exit 1; }
grep -q "^base: origin/trunk\$" "$tmp/facts.out" || { cat "$tmp/facts.out" >&2; echo "E12: the base is not origin/HEAD resolved to origin/trunk" >&2; exit 1; }
gc2 checkout -q trunk; gc2 checkout -qb develop; gc2 push -q origin develop; gc2 checkout -q work
printf '## Code review\n- Base branch: `develop`\n' > "$fc/AGENTS.md"; gc2 add -A; gc2 commit -qm agents
(cd "$fc" && python3 "$rf") > "$tmp/facts.out" 2>&1 || { cat "$tmp/facts.out" >&2; echo "E12: failed with AGENTS.md" >&2; exit 1; }
grep -q "^base: origin/develop\$" "$tmp/facts.out" || { cat "$tmp/facts.out" >&2; echo "E12: the base of AGENTS.md was not used" >&2; exit 1; }
(cd "$fc" && python3 "$rf" trunk) > "$tmp/facts.out" 2>&1 || { echo "E12: failed with an argument" >&2; exit 1; }
grep -q "^base: origin/trunk\$" "$tmp/facts.out" || { cat "$tmp/facts.out" >&2; echo "E12: the argument did not win over AGENTS.md" >&2; exit 1; }
echo "▶ review: la tarea de la rama y la auditoría de task-done (review_facts.py, R3, E8 E11 E13 de 95-hechos-de-la-review, D-0032)"
ft="$tmp/facts-task"; git init -q -b main "$ft"
gt() { git -C "$ft" -c user.name=t -c user.email=t@t "$@"; }
mkdir -p "$ft/docs/changes/42-cancelar/tasks"; echo base > "$ft/a.txt"
printf '# Cancelar\nstatus: open\n\n## Mapa de ejemplos\n```\nRule R1: x\n  E1: cancelar funciona\n```\n' > "$ft/docs/changes/42-cancelar/README.md"
printf -- '---\nid: T2\ntitle: cancelar\nstatus: todo\ndepends_on: []\nexamples: [E1]\nverification: true\n---\n**Propósito:** x\n' > "$ft/docs/changes/42-cancelar/tasks/T2-cancelar.md"
gt add -A; gt commit -qm base
gt checkout -qb 42-cancelar/T2; echo '// TODO: later' > "$ft/b.js"; gt add -A; gt commit -qm "feat(T2): b"
(cd "$ft" && python3 "$rf" main) > "$tmp/facts.out" 2>&1 || { cat "$tmp/facts.out" >&2; echo "E8: failed on a task branch" >&2; exit 1; }
grep -q "^tarea: docs/changes/42-cancelar/tasks/T2-cancelar.md (todo)\$" "$tmp/facts.out" || { cat "$tmp/facts.out" >&2; echo "E8: the task file and its status are missing" >&2; exit 1; }
grep -q "^auditoría: código [0-9]" "$tmp/facts.out" && grep -q -- "--- audit of" "$tmp/facts.out" || { cat "$tmp/facts.out" >&2; echo "E8: the audit output and its exit code are missing" >&2; exit 1; }
[ "$(tail -n 2 "$tmp/facts.out" | head -n 1)" = "TODO sin ticket:" ] || { cat "$tmp/facts.out" >&2; echo "E8: the TODO section is not the last one" >&2; exit 1; }
gt checkout -q -b fix/errata main; echo x >> "$ft/a.txt"; gt commit -qam "fix: errata"
(cd "$ft" && python3 "$rf" main) > "$tmp/facts.out" 2>&1 || { echo "E11: failed on a branch with no change folder" >&2; exit 1; }
grep -q "^tarea: ninguna\$" "$tmp/facts.out" || { cat "$tmp/facts.out" >&2; echo "E11: tarea: ninguna is missing" >&2; exit 1; }
grep -q "audit\|^auditoría" "$tmp/facts.out" && { cat "$tmp/facts.out" >&2; echo "E11: the audit ran without a change folder" >&2; exit 1; }
gt checkout -q 42-cancelar/T2
# E13: no task-done next to the script (the audit cannot run); the rest of the facts still come out
iso="$tmp/facts-iso/review-context/scripts"; mkdir -p "$iso"; cp "$rf" "$iso/"
(cd "$ft" && python3 "$iso/review_facts.py" main) > "$tmp/facts.out" 2>&1 || { cat "$tmp/facts.out" >&2; echo "E13: failed when the audit cannot run" >&2; exit 1; }
grep -q "^auditoría: no comprobada (.\+)\$" "$tmp/facts.out" || { cat "$tmp/facts.out" >&2; echo "E13: auditoría: no comprobada (<motivo>) is missing" >&2; exit 1; }
grep -q "^b.js:1\$" "$tmp/facts.out" || { cat "$tmp/facts.out" >&2; echo "E13: the rest of the facts were lost" >&2; exit 1; }
echo "▶ review: el tamaño y los tramos de commits (review_facts.py, R3, E7 E10-E17 de tareas-por-objetivo, D-0060)"
# tramos_repo <dir> <threshold|none>: a repo with main (and .harness-config.toml, with the key unless "none"), checked out on a branch "feat"
tramos_repo() {
  git init -q -b main "$1"; echo base > "$1/README.md"
  [ "$2" = none ] && echo '[gate.control]' > "$1/.harness-config.toml" || printf '[review]\nmax_lines_per_reviewer = %s\n' "$2" > "$1/.harness-config.toml"
  git -C "$1" add -A; git -C "$1" -c user.name=t -c user.email=t@t commit -qm base; git -C "$1" checkout -qb feat
}
# tramos_commit <dir> <file> <lines> <message>: a commit that adds <lines> lines to <file>
tramos_commit() {
  for i in $(seq "$3"); do echo "line $i of $4"; done >> "$1/$2"
  git -C "$1" add -A; git -C "$1" -c user.name=t -c user.email=t@t commit -qm "$4"
}
tramos_out() { (cd "$1" && python3 "$rf" main) > "$tmp/tramos.out" 2>&1 || { cat "$tmp/tramos.out" >&2; echo "$2: review_facts.py failed" >&2; exit 1; }; }
tramos_has() { grep -q -- "$2" "$tmp/tramos.out" || { cat "$tmp/tramos.out" >&2; echo "$1: expected '$2'" >&2; exit 1; }; }
tr1="$tmp/tramos1"; tramos_repo "$tr1" 300
tramos_commit "$tr1" a.txt 120 "feat: c1"; tramos_commit "$tr1" b.txt 90 "feat: c2"; tramos_commit "$tr1" c.txt 150 "feat: c3"
tramos_commit "$tr1" d.txt 60 "feat: c4"; tramos_commit "$tr1" e.txt 100 "feat: c5"
tramos_out "$tr1" E11
hs() { git -C "$tr1" log --reverse --format=%h main..HEAD; }
mapfile -t h < <(hs)
tramos_has E7 "^tamaño: 520 líneas (3 tramos)\$"
tramos_has E11 "^tramo 1: ${h[0]}\.\.${h[1]} (210 líneas)\$"
tramos_has E17 "^tramo 2: ${h[2]}\.\.${h[3]} (210 líneas)\$"
tramos_has E17 "^tramo 3: ${h[4]}\.\.${h[4]} (100 líneas)\$"
[ "$(grep -c '^tramo [0-9]*:' "$tmp/tramos.out")" = 3 ] || { cat "$tmp/tramos.out" >&2; echo "E17: expected exactly 3 tramos" >&2; exit 1; }
# E10: the branch fits in one tramo, base..HEAD as today
tr2="$tmp/tramos2"; tramos_repo "$tr2" 300; tramos_commit "$tr2" a.txt 90 "feat: c1"; tramos_commit "$tr2" b.txt 90 "feat: c2"
tramos_out "$tr2" E10
tramos_has E10 "^tamaño: 180 líneas (1 tramo)\$"; tramos_has E10 "^tramo 1: origin/main\.\.HEAD (180 líneas)\$\|^tramo 1: main\.\.HEAD (180 líneas)\$"
# E12: test(T2) and the commit after it stay in one tramo although together they pass the threshold
tr3="$tmp/tramos3"; tramos_repo "$tr3" 300
tramos_commit "$tr3" a.txt 50 "docs: c1"; tramos_commit "$tr3" t.txt 200 "test(T2): E1 red"; tramos_commit "$tr3" f.txt 200 "feat(T2): green"
tramos_out "$tr3" E12; mapfile -t h < <(git -C "$tr3" log --reverse --format=%h main..HEAD)
tramos_has E12 "^tramo 2: ${h[1]}\.\.${h[2]} (400 líneas)"; tramos_has E12 "^tamaño: 450 líneas (2 tramos)\$"
# E13: a commit over the threshold is a tramo of its own, marked
tr4="$tmp/tramos4"; tramos_repo "$tr4" 300
tramos_commit "$tr4" a.txt 100 "feat: c1"; tramos_commit "$tr4" b.txt 400 "feat: big"; tramos_commit "$tr4" c.txt 100 "feat: c3"
tramos_out "$tr4" E13; mapfile -t h < <(git -C "$tr4" log --reverse --format=%h main..HEAD)
tramos_has E13 "^tramo 2: ${h[1]}\.\.${h[1]} (400 líneas) tramo grande\$"
[ "$(grep -c 'tramo grande' "$tmp/tramos.out")" = 1 ] || { cat "$tmp/tramos.out" >&2; echo "E13: only the big one is marked" >&2; exit 1; }
# E14: without the key there is one tramo, whatever the size
tr5="$tmp/tramos5"; tramos_repo "$tr5" none; tramos_commit "$tr5" a.txt 400 "feat: c1"; tramos_commit "$tr5" b.txt 120 "feat: c2"
tramos_out "$tr5" E14; tramos_has E14 "^tamaño: 520 líneas (1 tramo)\$"
[ "$(grep -c '^tramo [0-9]*:' "$tmp/tramos.out")" = 1 ] || { cat "$tmp/tramos.out" >&2; echo "E14: expected a single tramo" >&2; exit 1; }
# E15: the threshold of the branch is not used: the base one (300) is
tr6="$tmp/tramos6"; tramos_repo "$tr6" 300
printf '[review]\nmax_lines_per_reviewer = 10000\n' > "$tr6/.harness-config.toml"; git -C "$tr6" -c user.name=t -c user.email=t@t commit -qam "chore: raise the threshold"
tramos_commit "$tr6" a.txt 200 "feat: c1"; tramos_commit "$tr6" b.txt 200 "feat: c2"
tramos_out "$tr6" E15; tramos_has E15 "^tamaño: 402 líneas (2 tramos)\$"
# E16: lockfiles, snapshots and generated files do not count
tr7="$tmp/tramos7"; tramos_repo "$tr7" 300
for i in $(seq 2000); do echo "dep $i"; done > "$tr7/uv.lock"; git -C "$tr7" add -A; git -C "$tr7" -c user.name=t -c user.email=t@t commit -qm "chore: lock"
tramos_commit "$tr7" a.txt 250 "feat: c1"
tramos_out "$tr7" E16; tramos_has E16 "^tamaño: 250 líneas (1 tramo)\$"
echo "▶ review: review-prepush revisa por tramos con una pasada de costuras (R4, E18-E24 de tareas-por-objetivo, D-0060)"
python3 - <<'EOF2' || { echo "E18-E24: review-prepush or the agents do not say how a branch with several tramos is reviewed (D-0060)" >&2; exit 1; }
import re
from pathlib import Path
pre = Path("skills/review-prepush/SKILL.md").read_text(encoding="utf-8")
cr = Path("agents/code-reviewer.md").read_text(encoding="utf-8")
fv = Path("agents/finding-verifier.md").read_text(encoding="utf-8")
bad = []
def sec(t, h):  # a "## ..." section up to the next one
    m = re.search(rf"^## {h}.*?(?=^## |\Z)", t, re.S | re.M)
    return m.group(0) if m else ""
def has(t, pat):
    return bool(re.search(pat, t, re.S | re.I))
step3, step4, step5 = sec(pre, "Step 3"), sec(pre, "Step 4"), sec(pre, "Step 5")
tramos = step3  # the by-tramo review is described in Step 3
for name, ok in {
    "E18 one code-reviewer per tramo, in parallel": has(tramos, r"one `code-reviewer` per tramo") and has(tramos, r"in parallel"),
    "E18 each brief carries the diff a..b of its tramo": has(tramos, r"git diff <a>\^\.\.<b>"),
    "E18 each brief carries the task and the whole facts": has(tramos, r"every tramo brief.*task.*facts|brief of each tramo.*task.*facts"),
    "E18 each brief orders to read git diff <base>...HEAD": has(tramos, r"git diff <base>\.\.\.HEAD.*(before|if).*(missing|absent)|(missing|absent).*git diff <base>\.\.\.HEAD"),
    "E18 one tramo is today's review": has(tramos, r"(single|one|1) tramo.*(today|as before|unchanged)|(today|as before|unchanged).*(single|one|1) tramo"),
    "E19 code-reviewer reads the branch diff before reporting something absent": has(cr, r"tramo") and has(cr, r"git diff <base>\.\.\.HEAD") and has(cr, r"absent|missing"),
    "E20 finding-verifier confirms only what is true in HEAD": has(fv, r"true in `?HEAD`?") and has(fv, r"tramo"),
    "E20 Step 4 gives the verifier HEAD (the whole-branch diff)": has(step4, r"HEAD") and has(step4, r"tramo"),
    "E21 findings repeated across tramos appear once": has(step4, r"same finding.*(once|merge)|(merge|once).*same finding|repeated.*tramo.*(once|merge)"),
    "E22 a seams pass by one more code-reviewer without history, for 2 or more tramos": has(tramos, r"one more `code-reviewer`") and has(tramos, r"seams") and has(tramos, r"2 or more tramos|two or more tramos|several tramos"),
    "E22 the seams brief: what each tramo exposes, who uses it in another, the examples of the task": has(tramos, r"expose") and has(tramos, r"examples of the task"),
    "E22 no seams pass with one tramo": has(tramos, r"(single|one|1) tramo.*no seams|no seams.*(single|one|1) tramo|without (a )?seams"),
    "E22 the report has a Seams section": has(step5, r"Seams"),
    "E22 the code-reviewer knows its seams role": has(cr, r"seams"),
    "E23 a confirmed Critical in a tramo or in the seams blocks": has(step5, r"confirmed Critical.*(any tramo|tramo).*seams|confirmed Critical.*seams"),
    "E24 without subagents the tramos go one after another in the main session": has(step3, r"without subagents.*tramos.*one after another|tramos.*one after another.*main session"),
    "E24 and Verification says it": has(pre, r"tramos (were )?reviewed one after another|tramos.*Verification"),
}.items():
    if not ok:
        bad.append(name)
if bad:
    print("\n".join(bad))
    raise SystemExit(1)
EOF2
echo "▶ review: la review usa los resultados del hook y no ejecuta nada (R4, E13 E14 de 97-verificacion-en-el-hook, D-0061)"
python3 - <<'EOF2' || { echo "97 E13/E14: review-prepush or review-context do not say what to do with REVIEW_KIT_VERIFICATION (D-0061)" >&2; exit 1; }
import re
from pathlib import Path
def sec(text, pat):
    m = re.search(pat + r".*?(?=^## |\Z)", text, re.S | re.M)
    return m.group(0) if m else ""
pre = sec(Path("skills/review-prepush/SKILL.md").read_text(encoding="utf-8"), r"^## Step 2")
ctx = sec(Path("skills/review-context/SKILL.md").read_text(encoding="utf-8"), r"^## 2\.")
bad = []
for name, s in (("review-prepush Step 2", pre), ("review-context §2", ctx)):
    # E13: with the variable naming a readable file, nothing is run; the file is quoted; Semgrep findings are candidates
    if "REVIEW_KIT_VERIFICATION" not in s: bad.append(f"E13 {name}: does not name REVIEW_KIT_VERIFICATION")
    if not re.search(r"readable file", s): bad.append(f"E13 {name}: does not say the variable must name a readable file")
    if not re.search(r"(?i)no verification command|run nothing|do not run", s): bad.append(f"E13 {name}: does not say to run nothing")
# the detail lives in review-context §2: quote, exit codes, Semgrep last line, candidates through the verifier
for w in ("exit code", "last line", "candidate", "verifier", "Semgrep"):
    if w not in ctx: bad.append(f"E13 review-context §2: missing '{w}' for the hook results")
# E14: without the variable, today's step 2 stays
if not re.search(r"(?i)(without|not set|unset)", pre): bad.append("E14 review-prepush Step 2: does not say what happens without the variable")
for w in ("aggregate command", "only read-only commands", "§2.6"):
    if w not in pre + ctx: bad.append(f"E14: today's step 2 lost '{w}'")
if "semgrep_added.py" not in ctx or "AGENTS.md" not in ctx: bad.append("E14 review-context §2: lost the commands from AGENTS.md or semgrep_added.py")
# T3 E14: a debtector section in the hook's file gives candidates with Source: debtector
# T3 E15: without the hook, review-context §2.7 runs debtector_diff.py when the base enables it; exit 2 -> skipped
# T3 E16: without the key in the base, the review neither runs nor mentions debtector
rs = Path("skills/review-report/SKILL.md").read_text(encoding="utf-8")
if "debtector" not in re.search(r"\*\*Source:\*\*.*", rs).group(0): bad.append("T3: review-report Source list lacks debtector")
for w in ("## debtector (architecture)", "debtector_diff.py", "debtector not available — skipped", "`[review] debtector`", "Source: debtector", "temporary git worktree"):
    if w not in ctx: bad.append(f"T3 review-context §2: missing '{w}'")
if not re.search(r"(?i)do nothing and do not mention", ctx): bad.append("T3 E16: review-context §2.7 does not say to stay silent without the key")
for name, f in (("review-prepush", pre), ("review-pr", Path("skills/review-pr/SKILL.md").read_text(encoding="utf-8"))):
    if "§2.7" not in f: bad.append(f"T3 {name}: does not cite §2.7")
if bad: print("\n".join(bad)); raise SystemExit(1)
EOF2
echo "✔ todo en verde"
