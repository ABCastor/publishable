#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016  # ok() and bad() always succeed (A && ok || bad is if-then-else); fixture text keeps a literal $.
# Behaviour tests for `publishable check`. Every case plants one defect in a throwaway
# repository and demands the rule that should catch it. Needs git, gitleaks, jq and perl.
set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cli="$root/bin/publishable"
T="$(mktemp -d "${TMPDIR:-/tmp}/publishable-test.XXXXXX")"
T="$(cd "$T" && pwd -P)"
trap 'rm -rf "$T"' EXIT

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 XDG_CONFIG_HOME="$T/xdg"
unset PUBLISHABLE_DENYLIST PUBLISHABLE_CODE_ROOTS PUBLISHABLE_RULES_PATH PUBLISHABLE_RULES_READY PUBLISHABLE_FINGERPRINT_FILES
mkdir -p "$T/bin" "$T/code" "$T/state"
cat > "$T/bin/gh" <<'SH'
#!/bin/sh
case "$*" in
  *"--json description"*) echo "A fixture repository used by the tests" ;;
  *) exit 1 ;;
esac
SH
chmod +x "$T/bin/gh"
export PATH="$T/bin:$PATH"

NAME="Pub Lisher"
EMAIL="publisher@example.com"
rules="$T/rules.toml"
cp "$root/personal.toml.example" "$rules"
config="$T/config"
write_config() {
  {
    printf 'author_name=%s\nauthor_email=%s\ngithub_handle=example-user\n' "$NAME" "$EMAIL"
    printf 'rules_path=%s\nrules_ready=true\ncode_roots=%s\n' "$rules" "$T/code"
    printf 'checks_dir=%s\n' "$T/checks.d"
    printf '%s\n' "$@"
  } > "$config"
}
write_config
export PUBLISHABLE_CONFIG_FILE="$config" PUBLISHABLE_STATE_DIR="$T/state"

pass=0 fail=0
ok()  { pass=$((pass + 1)); printf 'PASS %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s\n' "$1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/     /' | head -30; }

g() { git -C "$repo" "$@"; }
mkfix() { # name [remote-url ...]
  local name="$1" url i=0; shift
  repo="$T/code/$name"
  git -c init.templateDir= init -q -b main "$repo"
  g config core.hooksPath /dev/null; g config commit.gpgsign false
  g config user.name "$NAME"; g config user.email "$EMAIL"
  [ "$#" -gt 0 ] || set -- "https://github.com/example-org/${name}.git"
  for url in "$@"; do
    if [ "$i" -eq 0 ]; then g remote add origin "$url"; else g remote add "extra$i" "$url"; fi
    i=$((i + 1))
  done
  printf '# Fixture\n\nA fixture.\n' > "$repo/README.md"
  printf 'MIT License\n' > "$repo/LICENSE"
  printf '.env\n.publish-denylist\nCHANGES.log\n' > "$repo/.gitignore"
  printf 'print("hello")\n' > "$repo/app.py"
  g add -A; g commit -qm "Initial commit"
}
commit_all() { g add -A; g commit -qm "${1:-Change}"; }
check() { out="$("$cli" check --format machine "$@" 2>&1)"; rc=$?; }
has() { printf '%s\n' "$out" | grep -q "^BLOCKING|section=$1|.*|rule=$2|"; }
want_block() { # label section rule
  if [ "$rc" -eq 1 ] && has "$2" "$3"; then ok "$1"; else bad "$1 (rc=$rc, want $2/$3)" "$(printf '%s\n' "$out" | grep -E '^(BLOCKING|AUDIT)')"; fi
}
want_clean() {
  if [ "$rc" -eq 0 ] && printf '%s\n' "$out" | grep -q '^AUDIT: CLEAN$'; then ok "$1"; else bad "$1 (rc=$rc, want clean)" "$(printf '%s\n' "$out" | grep -E '^(BLOCKING|AUDIT)')"; fi
}
stamp_of() { printf '%s/%s' "$T/state" "$(printf '%s' "$1" | { shasum -a 256 2>/dev/null || sha256sum; } | awk '{print $1}')"; }

# --- clean baseline and the stamp ------------------------------------------------------
mkfix clean
check "$repo"; want_clean "clean repository passes"
stamp="$(stamp_of "$repo")"
grep -q '^status=clean$' "$stamp" && ok "stamp says clean" || bad "stamp says clean" "$(cat "$stamp")"
grep -q '^history_scope=HEAD$' "$stamp" && ok "stamp records the HEAD scope" || bad "stamp records the HEAD scope"
. "$root/lib/common.sh"
grep -q "^engine_hash=$(publishable_engine_hash "$root")$" "$stamp" && ok "stamp carries the engine hash" || bad "stamp carries the engine hash"
grep -q "^input=MISSING $repo/.publish-denylist$" "$stamp" && ok "stamp records an absent denylist" || bad "stamp records an absent denylist" "$(cat "$stamp")"
grep -q "^input=[0-9a-f]\{64\} $rules$" "$stamp" && ok "stamp records the rules file" || bad "stamp records the rules file"
check --all-refs "$repo"; grep -q '^history_scope=--all$' "$stamp" && ok "--all-refs stamp records the wide scope" || bad "--all-refs stamp records the wide scope"

# --- secrets and history scope ---------------------------------------------------------
mkfix secret
tok="ghp_$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 36)"
printf 'token = "%s"\n' "$tok" > "$repo/settings.txt"; commit_all "Add"
rm "$repo/settings.txt"; commit_all "Remove"
check "$repo"; want_block "secret in an old commit" SECRETS github-pat
printf '%s\n' "$out" | grep -q "$tok" && bad "secret value never printed" || ok "secret value never printed"
mkfix scope
g checkout -q -b side; printf 'token = "%s"\n' "$tok" > "$repo/side.txt"; commit_all "Side"; g checkout -q main
check "$repo"; want_clean "HEAD scope ignores an unrelated local branch"
check --all-refs "$repo"; want_block "--all-refs scans every branch" SECRETS github-pat

# --- identity in test paths ------------------------------------------------------------
mkfix testpaths
mkdir -p "$repo/tests"; printf 'author = "Example Person"\n' > "$repo/tests/test_a.py"; commit_all "Tests"
check "$repo"; want_block "identity inside tests/ is scanned" PERSONAL_DATA personal-primary-name
perl -pi -e 's/\(\?:test\|tests\|fixtures\)/(?:fixtures|tests|test)/' "$rules"
check "$repo"; want_block "a reordered test allowlist is still removed" PERSONAL_DATA personal-primary-name
cp "$root/personal.toml.example" "$rules"
printf '\n[[allowlists]]\ndescription = "one-line"\npaths = ["(?:^|/)tests/"]\n' >> "$rules"
check "$repo"; want_block "an unremovable test allowlist blocks" SECRETS identity-test-scan-error
cp "$root/personal.toml.example" "$rules"

# --- owner exemption -------------------------------------------------------------------
write_config "exempt_owner=example-org" "exempt_rules=personal-primary-name"
mkfix exempt
printf 'Made by Example Person.\n' > "$repo/CREDITS.md"; commit_all "Credits"
check "$repo"; want_clean "exempt rule passes when every remote is the exempt owner"
printf '%s\n' "$out" | grep -q 'status=allowed-by-owner-exemption' && ok "exemption is reported" || bad "exemption is reported"
g remote add other "https://github.com/someone-else/exempt.git"
check "$repo"; want_block "one foreign remote keeps the rule blocking" PERSONAL_DATA personal-primary-name
write_config

write_config "exempt_owner=example-org" "exempt_rules=personal-primary-name" 'exempt_readme_line_pattern=link-profile\.svg'
mkfix readme-row "https://github.com/someone-else/readme-row.git"
printf '# Fixture\n\n<a href="https://example.com/p"><img src="docs/link-profile.svg"> Example Person</a>\n' > "$repo/README.md"; commit_all "Row"
check "$repo"; want_clean "an exempt rule passes on a README line matching the line pattern, on any remote"
printf 'By Example Person.\n' >> "$repo/README.md"; commit_all "Prose"
check "$repo"; want_block "the same rule on another README line blocks" PERSONAL_DATA personal-primary-name
mkfix readme-row-elsewhere "https://github.com/someone-else/readme-row-elsewhere.git"
printf '<img src="docs/link-profile.svg"> Example Person\n' > "$repo/NOTES.md"; commit_all "Notes"
check "$repo"; want_block "the line pattern applies to README files only" PERSONAL_DATA personal-primary-name
write_config

write_config "exempt_owner=example-org" "exempt_identities=Co Founder <co@example.org>"
mkfix cofounder
printf 'more\n' >> "$repo/app.py"; g add -A
g -c user.name="Co Founder" -c user.email="co@example.org" commit -qm "Co-founder change"
check "$repo"; want_clean "an exempt identity may author on a repo whose every remote is the exempt owner"
g remote add other "https://github.com/someone-else/cofounder.git"
check "$repo"; want_block "one foreign remote keeps an exempt identity blocking" AI_ATTRIBUTION public-author-identity-mismatch
mkfix cofounder-wrong-email
printf 'more\n' >> "$repo/app.py"; g add -A
g -c user.name="Co Founder" -c user.email="other@example.org" commit -qm "Same name, other email"
check "$repo"; want_block "an exempt identity must match name and email" AI_ATTRIBUTION public-author-identity-mismatch
write_config

# --- opt-in legal identity paragraphs --------------------------------------------------
write_config 'legal_identity_paths=**/privacy/** **/legal/** src/notices/privacy.md' 'legal_identity_rules=personal-primary-name'
legal_fixture() {
  mkfix "$1"
  mkdir -p "$repo/$(dirname "$2")"
  printf '%s\n' "$3" > "$repo/$2"; commit_all "Notice"
  check "$repo"
}
legal_fixture legal-clean apps/privacy/index.html '<p data-legal-identity>No identifying text.</p>'
want_clean "legal control passes"
legal_fixture legal-outside index.html '<p>Example Person</p>'
want_block "identity outside a legal path blocks" PERSONAL_DATA personal-primary-name
legal_fixture legal-unmarked apps/privacy/index.html '<p>Example Person</p>'
want_block "unmarked identity on a legal page blocks" PERSONAL_DATA personal-primary-name
legal_fixture legal-marked apps/privacy/index.html '<p data-legal-identity>Example Person</p>'
want_clean "marked identity on a legal path passes"
legal_fixture legal-nonlegal index.html '<p data-legal-identity>Example Person</p>'
want_block "marked identity on a nonlegal path blocks" PERSONAL_DATA personal-primary-name
legal_fixture legal-mixed apps/privacy/index.html '<p data-legal-identity>Example Person</p><p>Example Person</p>'
want_block "same-line identity outside the marked paragraph still blocks" PERSONAL_DATA personal-primary-name
legal_fixture legal-history apps/privacy/index.html '<p>Example Person</p>'
printf '<p data-legal-identity>Example Person</p>\n' > "$repo/apps/privacy/index.html"; commit_all "Mark"
check "$repo"; want_block "marking the current file never exempts an unmarked historical blob" PERSONAL_DATA personal-primary-name
legal_fixture legal-source src/notices/privacy.md '<p data-legal-identity>Example Person</p>'
want_clean "explicit source alias passes"
legal_fixture legal-unicode apps/privacy/it/index.html '<p data-legal-identity>Il titolare è Example Person, in Italia.</p>'
want_clean "byte ranges work after multilingual text"
legal_fixture legal-multiline privacy/index.html $'<p data-legal-identity>\nExample\nPerson\n</p>'
want_clean "multiline identity range passes only within the text block"
legal_fixture legal-no-optin apps/privacy/index.html '<p data-legal-identity>Example Person</p>'
write_config
check "$repo"; want_block "legal identity is off by default" PERSONAL_DATA personal-primary-name
write_config 'legal_identity_paths=**/privacy/**' 'legal_identity_rules=personal-primary-name github-pat personal-email'
legal_fixture legal-secret apps/privacy/index.html "<p data-legal-identity>Example Person token = \"$tok\"</p>"
want_block "secrets inside the identity block still block" SECRETS github-pat
legal_fixture legal-email apps/privacy/index.html '<p data-legal-identity>you@example.com</p>'
want_block "personal email cannot use legal identity permission" PERSONAL_DATA personal-email
for variant in \
  '<!-- <p data-legal-identity>Example Person</p> -->' \
  '<script>const x = "<p data-legal-identity>Example Person</p>";</script>' \
  '<p data-legal-identity>Example Person' \
  '<p data-legal-identity><span>Example Person</span></p>' \
  '<p data-legal-identity title="Example Person">Controller</p>' \
  '<template><p data-legal-identity>Example Person</p></template>'; do
  legal_fixture "legal-malformed-$pass" apps/privacy/index.html "$variant"
  want_block "non-text, malformed or inert identity markup blocks" PERSONAL_DATA personal-primary-name
done
write_config

# BR-PUB-HUMAN
# Incoming history is actually pushed and fetched, not simulated with hand-written refs.
mk_incoming() {
  local name="$1" bare="$T/$1.git" base="${2:-main}"
  git -c init.templateDir= init -q --bare -b main "$bare"
  mkfix "$name" "$bare"
  g push -q -u origin "main:$base"
  peer="$T/$name-peer"
  git -c init.templateDir= clone -q -b "$base" "$bare" "$peer"
  git -C "$peer" config core.hooksPath /dev/null
  git -C "$peer" config commit.gpgsign false
  git -C "$peer" config user.name "Other Human"
  git -C "$peer" config user.email "human@example.org"
  git -C "$peer" checkout -q -b contribution
}
fetch_incoming() {
  git -C "$peer" push -q origin contribution
  g fetch -q origin
  g merge -q --no-ff origin/contribution -m "Merge contribution"
}

# --- fetched human authorship ----------------------------------------------------------
# BR-PUB-HUMAN
mk_incoming incoming-human
printf 'human change\n' > "$peer/human.txt"
git -C "$peer" add -A; git -C "$peer" commit -qm "Human change"
human_sha="$(git -C "$peer" rev-parse HEAD)"
human_metadata="$(git -C "$peer" show -s --format='%an <%ae> / %cn <%ce>' HEAD)"
printf 'web merge\n' > "$peer/web.txt"
git -C "$peer" add -A
GIT_COMMITTER_NAME="GitHub" GIT_COMMITTER_EMAIL="noreply@users.noreply.github.com" git -C "$peer" commit -qm "Web merge"
web_sha="$(git -C "$peer" rev-parse HEAD)"
web_metadata="$(git -C "$peer" show -s --format='%an <%ae> / %cn <%ce>' HEAD)"
fetch_incoming
check "$repo"; want_clean "fetched humans outside the tracked upstream retain authorship"
check --all-refs "$repo"; want_clean "--all-refs preserves fetched humans and GitHub web committers"
if g merge-base --is-ancestor "$human_sha" HEAD && g merge-base --is-ancestor "$web_sha" HEAD \
    && [ "$(g show -s --format='%an <%ae> / %cn <%ce>' "$human_sha")" = "$human_metadata" ] \
    && [ "$(g show -s --format='%an <%ae> / %cn <%ce>' "$web_sha")" = "$web_metadata" ]; then
  ok "incoming commit hashes and author/committer metadata are unchanged"
else
  bad "incoming commit hashes and author/committer metadata are unchanged"
fi
g config user.email other@example.com
check "$repo"; want_block "fetched humans do not exempt the local configured identity" AI_ATTRIBUTION public-author-config-mismatch
g config user.email "$EMAIL"
printf 'local change\n' > "$repo/local.txt"; g add -A
g -c user.name="Other Human" -c user.email="human@example.org" commit -qm "Local wrong author"
check "$repo"; want_block "a new local wrong author after incoming humans still blocks" AI_ATTRIBUTION public-author-identity-mismatch
check --all-refs "$repo"; want_block "--all-refs still blocks a new local wrong author" AI_ATTRIBUTION public-author-identity-mismatch

# BR-PUB-HUMAN
mk_incoming incoming-no-default base
printf 'human change\n' > "$peer/human.txt"
git -C "$peer" add -A; git -C "$peer" commit -qm "Human change"
fetch_incoming
g branch --unset-upstream
check "$repo"; want_clean "fetched humans pass without an upstream or remote default branch"
printf 'local change\n' > "$repo/local.txt"; g add -A
g -c user.name="Other Human" -c user.email="human@example.org" commit -qm "Local wrong author"
check "$repo"; want_block "remote subtraction with --not still catches a new local wrong author" AI_ATTRIBUTION public-author-identity-mismatch

# BR-PUB-HUMAN
for incoming_ai in Clau""de Codex; do
  mk_incoming "incoming-$incoming_ai"
  printf 'AI change\n' > "$peer/ai.txt"; git -C "$peer" add -A
  GIT_AUTHOR_NAME="$incoming_ai" GIT_AUTHOR_EMAIL="ai@example.org" git -C "$peer" commit -qm "AI change"
  fetch_incoming
  check "$repo"; want_block "fetched $incoming_ai author still blocks" AI_ATTRIBUTION ai-author-identity
  check --all-refs "$repo"; want_block "--all-refs still blocks fetched $incoming_ai author" AI_ATTRIBUTION ai-author-identity
done

# BR-PUB-HUMAN
mk_incoming incoming-secret
incoming_tok="ghp_$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 36)"
printf 'token = "%s"\n' "$incoming_tok" > "$peer/settings.txt"
git -C "$peer" add -A; git -C "$peer" commit -qm "Add secret"
git -C "$peer" rm -q settings.txt; git -C "$peer" commit -qm "Remove secret"
fetch_incoming
check "$repo"; want_block "a deleted secret inherited from a fetched human still blocks" SECRETS github-pat
check --all-refs "$repo"; want_block "--all-refs still scans inherited human secrets" SECRETS github-pat

# BR-PUB-HUMAN
mk_incoming incoming-record
printf 'record\n' > "$peer/BUILD-LEDGER.md"
git -C "$peer" add -A; git -C "$peer" commit -qm "Add record"
git -C "$peer" rm -q BUILD-LEDGER.md; git -C "$peer" commit -qm "Remove record"
fetch_incoming
check "$repo"; want_block "human authorship exemption does not narrow the record scan" PROCESS_REVEAL internal-record-in-history
check --all-refs "$repo"; want_block "--all-refs still scans fetched human records" PROCESS_REVEAL internal-record-in-history

# --- process files and internal records ------------------------------------------------
mkfix records
mkdir -p "$repo/docs/adr" "$repo/.claude"
printf 'x\n' > "$repo/CLAUDE.md"; printf 'x\n' > "$repo/docs/adr/0001.md"; printf '{}\n' > "$repo/.claude/s.json"
printf 'x\n' > "$repo/CHANGES.log"; g add -A; g add -f CHANGES.log; g commit -qm "Records"
check "$repo"
want_block "agent instructions in the tree" PROCESS_REVEAL internal-record-in-tree
printf '%s\n' "$out" | grep -q 'file=docs/adr/0001.md|.*rule=internal-record-in-tree' && ok "decision record in the tree" || bad "decision record in the tree"
printf '%s\n' "$out" | grep -q 'file=CHANGES.log|.*rule=process-file-in-tree' && ok "hand-off log in the tree" || bad "hand-off log in the tree"
g rm -rq --cached CLAUDE.md docs .claude CHANGES.log; g commit -qm "Untrack"
check "$repo"
want_block "internal record in unpublished history" PROCESS_REVEAL internal-record-in-history
want_block "process file in history" PROCESS_REVEAL process-file-in-history

# --- contributor instructions and private-instruction markers --------------------------
mkfix contributor-instructions
printf 'Run the project tests before submitting a change.\n' > "$repo/AGENTS.md"
printf 'Use the documented project commands.\n' > "$repo/CLAUDE.md"
printf 'Follow the repository style.\n' > "$repo/GEMINI.md"
commit_all "Contributor instructions"
check "$repo"; want_clean "contributor AGENTS, CLAUDE and GEMINI files pass"
markers="$T/private-instruction-markers"
printf '# private marker fixture\nLiteral [private phrase]\n' > "$markers"
write_config "private_instruction_markers=$markers"
check "$repo"; want_clean "configured markers do not block ordinary contributor instructions"
grep -q "^input=[0-9a-f]\{64\} $markers$" "$(stamp_of "$repo")" && ok "stamp records the private marker file" || bad "stamp records the private marker file"
printf 'ordinary product text\n' > "$repo/product.md"
printf 'prefix literal [PRIVATE phrase] suffix\n' > "$repo/notes.txt"
commit_all "Product notes"
check "$repo"; want_block "a configured marker in any tracked file blocks" PROCESS_REVEAL private-instructions
printf '%s\n' "$out" | grep -q 'scope=tree|file=notes.txt|line=1|.*description=Private-instruction marker 1 ' \
  && ok "marker finding reports file, line and numeric id" || bad "marker finding reports file, line and numeric id" "$out"
printf '%s\n' "$out" | grep -qiF 'literal [private phrase]' && bad "marker text is never printed" || ok "marker text is never printed"
g rm -q notes.txt; commit_all "Remove marker"
check "$repo"; want_block "a marker in an added or changed unpublished file blocks in history" PROCESS_REVEAL private-instructions
printf '%s\n' "$out" | grep -q 'scope=unpublished-history|file=notes.txt|line=1|' \
  && ok "history marker finding reports file and line" || bad "history marker finding reports file and line" "$out"
write_config "private_instruction_markers=$T/missing-markers"
check "$repo"; want_clean "a missing marker file switches the content rule off"
printf '%s\n' "$out" | grep -q '^WARNING|section=PROCESS_REVEAL|.*Private-instruction content checking is off' \
  && ok "missing marker config warns" || bad "missing marker config warns" "$out"
printf '# comments only\n\n' > "$T/empty-markers"
write_config "private_instruction_markers=$T/empty-markers"
check "$repo"; want_clean "an empty marker file switches the content rule off"
printf '%s\n' "$out" | grep -q '^WARNING|section=PROCESS_REVEAL|.*Private-instruction content checking is off' \
  && ok "empty marker config warns" || bad "empty marker config warns" "$out"
write_config
check "$repo"; want_clean "an unset marker config switches the content rule off"
printf '%s\n' "$out" | grep -q '^WARNING|section=PROCESS_REVEAL|.*Private-instruction content checking is off' \
  && ok "unset marker config warns" || bad "unset marker config warns" "$out"

# --- hand-off payload ------------------------------------------------------------------
mkfix handoff
printf 'paid $1,234.56\n' > "$repo/CHANGES.log"
check "$repo"; want_block "currency figure in an untracked hand-off log" CROSS_CONTAMINATION handoff-log-figure-payload
printf 'see aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY\n' > "$repo/CHANGES.log"
check "$repo"; want_block "opaque id in an untracked hand-off log" CROSS_CONTAMINATION handoff-log-opaque-id

# --- denylists -------------------------------------------------------------------------
mkfix deny
printf 'zorblax\n' > "$repo/.publish-denylist"
printf 'my_zorblax_value = 1\n' > "$repo/model.py"; commit_all "Model"
check "$repo"; want_block "denylist term in a tracked file (snake_case)" PERSONAL_DATA repo-denylist
rm "$repo/model.py"; commit_all "Remove"
check "$repo"; want_block "denylist term in history" PERSONAL_DATA repo-denylist-history
grep -q "^input=[0-9a-f]\{64\} $repo/.publish-denylist$" "$(stamp_of "$repo")" && ok "stamp records the denylist" || bad "stamp records the denylist"
mkfix deny2
printf 'quintessa\n' > "$T/external-list.txt"
g config publishable.denylist "$T/external-list.txt"
printf 'quintessa lives here\n' > "$repo/notes.md"; commit_all "Notes"
check "$repo"; want_block "configured external denylist" PERSONAL_DATA repo-denylist
g config publishable.denylist "$T/missing-list.txt"
check "$repo"; want_block "unreadable configured denylist" PERSONAL_DATA configured-denylist-unreadable

# --- private-data lineage --------------------------------------------------------------
mkfix lineage
git -c init.templateDir= init -q "$T/code/lineage-data"
check "$repo"; want_block "private-data sibling without a denylist" PERSONAL_DATA private-data-lineage-without-denylist

# --- public identity and AI attribution ------------------------------------------------
mkfix ident
printf 'a\n' > "$repo/a.txt"; g add -A; g -c user.name=Someone -c user.email=s@example.com commit -qm "Wrong"
check "$repo"; want_block "wrong author in unpublished history" AI_ATTRIBUTION public-author-identity-mismatch
g config user.email other@example.com
check "$repo"; want_block "wrong repo-local identity" AI_ATTRIBUTION public-author-config-mismatch
write_config_no_identity() { printf 'rules_path=%s\nrules_ready=true\n' "$rules" > "$config"; }
write_config_no_identity
check "$repo"
printf '%s\n' "$out" | grep -q 'public_identity=not-configured' && ! has AI_ATTRIBUTION public-author-identity-mismatch \
  && ok "identity check is off when no identity is configured" || bad "identity check is off when no identity is configured"
write_config
mkfix ai
printf 'a\n' > "$repo/a.txt"; g add -A; GIT_AUTHOR_NAME="Copilot" GIT_AUTHOR_EMAIL="c@example.com" g commit -qm "AI"
check "$repo"; want_block "AI vendor as author" AI_ATTRIBUTION ai-author-identity
mkfix ai2
printf 'a\n' > "$repo/a.txt"; g add -A; GIT_COMMITTER_NAME="ChatGPT" GIT_COMMITTER_EMAIL="c@example.com" g commit -qm "AI"
check "$repo"; want_block "AI vendor as committer" AI_ATTRIBUTION ai-author-identity
mkfix ai3
ai_name="Clau""de"
printf 'a\n' > "$repo/a.txt"; g add -A; g commit -qm "Change" -m "Co-Authored-By: $ai_name <noreply@example.com>"
check "$repo"; want_block "AI co-author in a commit message" AI_ATTRIBUTION ai-attribution-message
printf 'Generated with %s\n' "$ai_name" > "$repo/NOTES.txt"; commit_all "Notes"
check "$repo"; want_block "AI attribution in a tracked file" AI_ATTRIBUTION ai-attribution-tree

# --- environment hygiene ---------------------------------------------------------------
mkfix envh
printf 'x\n' > "$repo/.gitignore"; printf 'KEY=1\n' > "$repo/.env.local"; commit_all "Env"
check "$repo"; want_block ".env not ignored" ENV_HYGIENE env-not-ignored
want_block "tracked env file" ENV_HYGIENE tracked-sensitive-config

# --- untrusted history and unborn repositories -----------------------------------------
mkfix shape
printf 'a\n' > "$repo/a.txt"; commit_all "Second"
git -c init.templateDir= clone -q --depth 1 "file://$repo" "$T/code/shallow" 2>/dev/null
check "$T/code/shallow"; want_block "shallow clone" REPOSITORY untrusted-history-shape
head_sha="$(g rev-parse HEAD)"; g replace "$head_sha" "$(g rev-parse HEAD~1)"
check "$repo"; want_block "replacement ref" REPOSITORY untrusted-history-shape
g replace -d "$head_sha" >/dev/null
mkdir -p "$repo/.git/info"; : > "$repo/.git/info/grafts"
check "$repo"; want_block "grafts file" REPOSITORY untrusted-history-shape
grep -q '^status=clean$' "$(stamp_of "$repo")" && bad "an early refusal leaves no clean stamp" || ok "an early refusal leaves no clean stamp"
rm -f "$repo/.git/info/grafts"
git -c init.templateDir= init -q "$T/code/unborn"
check "$T/code/unborn"
if [ "$rc" -eq 1 ] && printf '%s\n' "$out" | grep -q 'rule=unscanned-history' && [ "$(printf '%s\n' "$out" | grep -c '^== SUMMARY ==$')" -eq 1 ]; then
  ok "unborn repository is UNSCANNED with one summary"
else
  bad "unborn repository is UNSCANNED with one summary" "$out"
fi
check "$T/does-not-exist"; [ "$rc" -eq 2 ] && has REPOSITORY not-a-repository && ok "not a repository exits 2" || bad "not a repository exits 2"
out="$(cd "$T" && "$cli" check --format machine -- --help 2>&1)"; rc=$?
[ "$rc" -eq 2 ] && has REPOSITORY not-a-repository && ok "a path after -- is a path, even --help" || bad "a path after -- is a path, even --help (rc=$rc)" "$out"

# --- missing tools and rules -----------------------------------------------------------
restricted_path() { # tool -> PATH without it
  local dir="$T/without-$1" f
  if [ ! -d "$dir" ]; then
    mkdir -p "$dir"
    for f in /usr/local/bin/* /usr/bin/* /bin/* /opt/homebrew/bin/* "$T"/bin/*; do
      [ -x "$f" ] && [ ! -d "$f" ] && ln -sf "$f" "$dir/${f##*/}"
    done
    rm -f "$dir/$1"
  fi
  printf '%s' "$dir"
}
mkfix tools
out="$(PATH="$(restricted_path gitleaks)" "$cli" check --format machine "$repo" 2>&1)"; rc=$?
want_block "gitleaks missing blocks" SECRETS scanner-missing
out="$(PATH="$(restricted_path jq)" "$cli" check --format machine "$repo" 2>&1)"; rc=$?
want_block "jq missing blocks" SECRETS report-parser-missing
write_config "rules_path=$T/no-such-rules.toml"
check "$repo"; want_block "missing rules file blocks" SECRETS personal-config-missing
write_config "rules_ready=false"
check "$repo"; want_block "rules not ready blocks" SECRETS personal-config-unconfigured
write_config

# --- local checks ----------------------------------------------------------------------
mkdir -p "$T/checks.d"
mkfix plugins
printf '%s\n' '#!/usr/bin/env bash' \
  'grep -q "^app.py$" "$PUBLISHABLE_TRACKED_PATHS" && printf "BLOCKING|section=PUBLISH_BASICS|scope=tree|file=app.py|line=n/a|commit=HEAD|rule=house-rule|description=Fixture rule.\n"' \
  'exit 0' > "$T/checks.d/house.sh"
check "$repo"; want_block "a local check's finding blocks" PUBLISH_BASICS house-rule
printf '%s\n' "$out" | grep -q '^SUMMARY|section=PUBLISH_BASICS|blocking=1|' && ok "a local finding is counted" || bad "a local finding is counted"
grep -q "^input=[0-9a-f]\{64\} $T/checks.d/house.sh$" "$(stamp_of "$repo")" && ok "stamp records the local check" || bad "stamp records the local check"
printf '#!/usr/bin/env bash\nexit 3\n' > "$T/checks.d/house.sh"
check "$repo"; want_block "a failing local check blocks" PUBLISH_BASICS local-check-failed
printf '#!/usr/bin/env bash\necho "AUDIT: CLEAN"\n' > "$T/checks.d/house.sh"
check "$repo"; want_block "a local check printing anything else blocks" PUBLISH_BASICS local-check-failed
rm -f "$T/checks.d/house.sh"

# --- configuration and environment cannot switch a check off ---------------------------
mkfix hardening
mkdir -p "$repo/tests"; printf 'author = "Example Person"\n' > "$repo/tests/test_a.py"; commit_all "Tests"
write_config "test_path_rules=["
check "$repo"; want_block "an invalid test_path_rules pattern blocks instead of dropping findings" SECRETS invalid-test-path-rules
mkfix hardening-empty
write_config "test_path_rules=["
check "$repo"; want_block "an invalid test_path_rules pattern blocks even with nothing found" SECRETS invalid-test-path-rules
mkfix tilde-list
g config publishable.denylist "~nosuchuser-list/denylist"
mkdir -p "$T/cwd/~nosuchuser-list"; printf '# empty\n' > "$T/cwd/~nosuchuser-list/denylist"
out="$(cd "$T/cwd" && "$cli" check --format machine "$repo" 2>&1)"; rc=$?
want_block "a ~name denylist path resolves under HOME, never the working folder" PERSONAL_DATA configured-denylist-unreadable
# A multi-line keyword list mentioning "example" keeps every keyword in the test-path pass.
write_config
mkfix keywords
cat >> "$rules" <<'TOML'

[[rules]]
id = "personal-contact"
description = "Replace the contact address."
regex = '''contact@example\.org'''
keywords = [
  "contact@example.org",
  "zzzz-not-in-the-file",
]
TOML
mkdir -p "$repo/tests"; printf 'to = "contact@example.org"\n' > "$repo/tests/test_mail.py"; commit_all "Mail"
check "$repo"; want_block "a keyword mentioning example survives the test-path pass" PERSONAL_DATA personal-contact
cp "$root/personal.toml.example" "$rules"
# A one-line allowlist for example files cannot be removed, so the pass blocks.
mkfix example-line
printf '\n[[allowlists]]\ndescription = "one-line"\npaths = ["(?:^|/)[^/]*[.]example[.][^/]+$"]\n' >> "$rules"
printf 'author = "Example Person"\n' > "$repo/settings.example.py"; commit_all "Example"
check "$repo"; want_block "an unremovable example-path allowlist blocks" SECRETS identity-test-scan-error
cp "$root/personal.toml.example" "$rules"
# An exported shell function named like a command cannot skip a local check.
mkdir -p "$T/checks.d"
printf '%s\n' '#!/usr/bin/env bash' 'printf "BLOCKING|section=PUBLISH_BASICS|scope=tree|file=x|line=n/a|commit=HEAD|rule=always|description=Fixture.\n"' > "$T/checks.d/always.sh"
mkfix exported-function
out="$(env 'BASH_FUNC_bash%%=() { :; }' "$cli" check --format machine "$repo" 2>&1)"; rc=$?
want_block "an exported bash function cannot skip local checks" PUBLISH_BASICS always
rm -f "$T/checks.d/always.sh"
write_config "exempt_owner=example-org" "exempt_rules=github-pat personal-primary-name"
mkfix exempt-secret
printf 'token = "%s"\n' "$tok" > "$repo/settings.txt"; commit_all "Settings"
check "$repo"; want_block "an exemption never covers a secret rule" SECRETS github-pat
write_config
mkdir -p "$T/checks.d"
printf '%s\n' '#!/usr/bin/env bash' 'printf "BLOCKING|section=PUBLISH_BASICS|scope=tree|file=x|line=n/a|commit=HEAD|rule=always|description=Fixture.\n"' > "$T/checks.d/always.sh"
mkfix globs
out="$(env SHELLOPTS=noglob "$cli" check --format machine "$repo" 2>&1)"; rc=$?
want_block "an inherited noglob still runs local checks" PUBLISH_BASICS always
rm -f "$T/checks.d/always.sh"
mkfix noglob-lineage
git -c init.templateDir= init -q "$T/code/noglob-lineage-data"
out="$(env SHELLOPTS=noglob "$cli" check --format machine "$repo" 2>&1)"; rc=$?
want_block "an inherited noglob still finds a private-data sibling" PERSONAL_DATA private-data-lineage-without-denylist
mkfix upstream-conflict
g config publish-audit.publicUpstream example-user/product
g config publishable.publicUpstream someone/else
check "$repo"; want_block "two different publicUpstream declarations block" REPOSITORY public-upstream-conflict

# --- verified upstream file scope -----------------------------------------------------
mkfix upstream-files
g checkout -q --orphan upstream-base
g config user.name 'Upstream Author'; g config user.email upstream@example.invalid
printf 'token = "%s"\n' "$tok" > "$repo/upstream.txt"
printf 'token = "%s"\n' "$tok" > "$repo/café.txt"
printf 'Upstream instructions\n' > "$repo/AGENTS.md"
printf 'Co-Authored-By: %s\n' "$ai_name" > "$repo/credit.txt"
commit_all 'Upstream payload'
FIXTURE_UPSTREAM_HEAD="$(g rev-parse HEAD)"
export FIXTURE_UPSTREAM_HEAD
g config user.name "$NAME"; g config user.email "$EMAIL"
printf '%s\n' "$tok" > "$T/denylist"
g config publishable.denylist "$T/denylist"
g config publishable.publicUpstream third-party/product
cat > "$T/bin/gh" <<'SH'
#!/bin/sh
case "$*" in
  *repos/third-party/product/commits/main*) printf '%s\n' "$FIXTURE_UPSTREAM_HEAD" ;;
  *repos/third-party/product*) printf '%s\tmain\n' "${FIXTURE_UPSTREAM_NAME:-third-party/product}" ;;
  *"--json description"*) echo 'A fixture repository used by the tests' ;;
  *) exit 1 ;;
esac
SH
check "$repo"; want_clean 'verified upstream-only fake secret and process files are excluded'
printf '\nOur edit\n' >> "$repo/café.txt"
check "$repo"; want_block 'changed upstream file with a quoted path keeps denylist coverage' PERSONAL_DATA repo-denylist
g restore 'café.txt'
printf '\nOur edit\n' >> "$repo/upstream.txt"
check "$repo"; want_block 'fake secret in an unstaged changed file blocks' PERSONAL_DATA repo-denylist
g add upstream.txt
check "$repo"; want_block 'fake secret in a staged changed file blocks' PERSONAL_DATA repo-denylist
commit_all 'Our edit'
check "$repo"; want_block 'fake secret in a committed changed file blocks' PERSONAL_DATA repo-denylist
printf 'token = "%s"\n' "$tok" > "$repo/new.txt"; commit_all 'Our new file'
check "$repo"; want_block 'new secret is still scanned in our history' SECRETS github-pat
g config --unset publishable.publicUpstream
check "$repo"; want_block 'without verification whole-tree fake secret still blocks' PERSONAL_DATA repo-denylist
g config publishable.publicUpstream third-party/product
export FIXTURE_UPSTREAM_NAME=wrong/product
check "$repo"; want_block 'mismatched upstream never grants a file exemption' REPOSITORY public-upstream-unverified
unset FIXTURE_UPSTREAM_NAME

# Upstream moves on after our base: its newer edits to files we never touched are not ours.
mkfix upstream-moved
g checkout -q --orphan upstream-base
g config user.name 'Upstream Author'; g config user.email upstream@example.invalid
printf 'token = "%s"\n' "$tok" > "$repo/upstream.txt"
printf 'token = "%s"\n' "$tok" > "$repo/other.txt"
commit_all 'Upstream base'
upstream_base="$(g rev-parse HEAD)"
printf 'Upstream later edit\n' >> "$repo/upstream.txt"
commit_all 'Upstream moves on'
FIXTURE_UPSTREAM_HEAD="$(g rev-parse HEAD)"
g branch -q upstream-main
g checkout -q -B ours "$upstream_base"
g config user.name "$NAME"; g config user.email "$EMAIL"
printf 'ours\n' > "$repo/ours.txt"; commit_all 'Our change'
g config publishable.denylist "$T/denylist"
g config publishable.publicUpstream third-party/product
check "$repo"; want_clean 'a file only upstream changed after our base is not scanned'
printf '\nOur edit\n' >> "$repo/other.txt"; commit_all 'Our edit of an upstream file'
check "$repo"; want_block 'the same fake secret in a file we changed still blocks' PERSONAL_DATA repo-denylist
g reset -q --hard HEAD~1
g config --unset publishable.publicUpstream
check "$repo"; want_block 'without a declared upstream the whole tree is still scanned' PERSONAL_DATA repo-denylist
g config publishable.publicUpstream third-party/product
export FIXTURE_UPSTREAM_NAME=wrong/product
check "$repo"; want_block 'an unverified moved upstream fails closed' REPOSITORY public-upstream-unverified
unset FIXTURE_UPSTREAM_NAME
g checkout -q --orphan unrelated
g config user.name 'Upstream Author'; g config user.email upstream@example.invalid
g rm -rq --cached .; printf 'unrelated\n' > "$repo/unrelated.txt"; g add unrelated.txt; g commit -qm 'Unrelated upstream'
FIXTURE_UPSTREAM_HEAD="$(g rev-parse HEAD)"
g checkout -q -f ours; g clean -qfd
g config user.name "$NAME"; g config user.email "$EMAIL"
check "$repo"; want_block 'an upstream sharing no merge base keeps whole-tree file checks' PERSONAL_DATA repo-denylist

mkfix denylist-quoted-path
printf 'clean\n' > "$repo/café.txt"; commit_all 'Product file'
printf '%s\n' "$tok" > "$T/denylist"
g config publishable.denylist "$T/denylist"
printf 'token = "%s"\n' "$tok" > "$repo/café.txt"
check "$repo"; want_block 'whole-tree denylist keeps NUL-delimited quoted paths' PERSONAL_DATA repo-denylist

# --- human report ----------------------------------------------------------------------
mkfix human
printf 'x\n' > "$repo/BUILD-LEDGER.md"; commit_all "Record"
out="$("$cli" check --format human "$repo" 2>&1)"; rc=$?
printf '%s\n' "$out" | grep -q 'VERDICT: DO NOT PUBLISH' && printf '%s\n' "$out" | grep -q 'WORKING TREE: 1 blocking' \
  && ok "human report gives the verdict" || bad "human report gives the verdict" "$out"

# --- init produces a repository that passes ---------------------------------------------
"$cli" init made --lang shell --dir "$T/code" >/dev/null 2>&1
repo="$T/code/made"
if [ -f "$repo/README.md" ]; then
  git -c init.templateDir= init -q -b main "$repo"
  g config core.hooksPath /dev/null; g config user.name "$NAME"; g config user.email "$EMAIL"
  g add -A >/dev/null 2>&1; g commit -qm "Initial commit" >/dev/null 2>&1
  check "$repo"
  if ! printf '%s\n' "$out" | grep -qE 'rule=(internal-record|process-file)'; then ok "init scaffolds no internal records"; else bad "init scaffolds no internal records" "$out"; fi
else
  bad "init creates a project"
fi

printf '\ncheck.test: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
