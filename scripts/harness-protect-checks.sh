#!/usr/bin/env bash
# Ticket 03 — register the required status checks that ticket 01 deliberately
# left as `null`.
#
# Ticket 01's setup script set `required_status_checks: null` on purpose:
# registering a check that does not exist yet blocks every merge, including the
# human ones. Now the checks exist, so they get registered.
#
# Idempotent: safe to re-run. Requires gh CLI authenticated with repo admin.
#
#   REPO=org/roiam ./scripts/harness-protect-checks.sh
#
# It REFUSES to run until every context below has been observed reporting on a
# real PR in this repo. That precondition used to be a comment asking whoever
# ran this to remember the ordering; it is now checked, because getting it
# wrong bricks every merge in the repository — including the merge that would
# fix it. `FORCE=1` skips the preflight if you genuinely know better.

set -euo pipefail
: "${REPO:?Set REPO=owner/name}"

# GitHub Actions' app id, confirmed against real check runs in the scratch repo
# (KaloyanVeleshkiNew/test.harness PR #2, 2026-08-21). Pinning it matters: with
# the older bare-`contexts` form, ANY installed GitHub App may satisfy a
# required check by reporting one with a matching name. Binding each context to
# Actions means only these workflows can green these gates. A tighten, so ADR
# 0007 permits it without a reopen.
ACTIONS_APP_ID=15368

# The required list. Adding a row here is a policy change — it must be a check
# that already reports on EVERY pull request, not just the ones it applies to.
# A path-filtered workflow produces no check run at all on a PR it skips, and a
# required check that never reports is indistinguishable from one that is still
# running: the PR simply never becomes mergeable. Both workflows below run
# unconditionally and short-circuit internally for exactly this reason.
CONTEXTS=(
  "control-plane-guard"    # ticket 03 — the ratchet's enforcement backstop
  "mutation-score"         # ticket 03 — reports, never thresholds (ADR 0002)
  "agent-pr-review"        # ticket 02 — "the review RAN", not "the review approved"
  "harness-scripts-test"   # ticket 02 — the suite behind every claim the harness makes
  # Dependency and secrets scanning join this list when ticket 14 lands.
  # shared-understanding row 10 still requires them; they were split out at the
  # owner's direction so ticket 03 could ship without the GHAS decision.
)

# --- Preflight: has each context actually reported? -------------------------

if [ -z "${FORCE:-}" ]; then
  echo "== Preflight: looking for each context on recent pull requests =="

  seen_file=$(mktemp)
  trap 'rm -f "$seen_file"' EXIT

  shas=$(gh api "repos/$REPO/pulls?state=all&per_page=30" --jq '.[].head.sha')
  if [ -z "$shas" ]; then
    echo "No pull requests found in $REPO. Open one and let the checks run first." >&2
    exit 1
  fi

  for sha in $shas; do
    gh api "repos/$REPO/commits/$sha/check-runs" --jq '.check_runs[].name' 2>/dev/null \
      >> "$seen_file" || true
  done
  sort -u -o "$seen_file" "$seen_file"

  missing=()
  for ctx in "${CONTEXTS[@]}"; do
    if grep -qxF -- "$ctx" "$seen_file"; then
      echo "  ok      $ctx"
    else
      echo "  MISSING $ctx"
      missing+=("$ctx")
    fi
  done

  if [ "${#missing[@]}" -ne 0 ]; then
    cat >&2 <<EOF

REFUSING to write branch protection.

${#missing[@]} required context(s) have never reported on a PR in $REPO:
$(printf '  - %s\n' "${missing[@]}")

Check names seen on recent PRs:
$(sed 's/^/  - /' "$seen_file")

GitHub matches required checks by name. A context that never reports and a
context whose name is a typo look identical from the branch-protection side,
and both block every merge permanently. Land the workflows, let them report on
one real PR, then re-run this.

If a listed context is genuinely expected not to report yet, remove it from
CONTEXTS rather than forcing past this. FORCE=1 overrides.
EOF
    exit 1
  fi
  echo
fi

# --- Write protection -------------------------------------------------------

echo "== Registering required status checks on $REPO =="

# Built rather than heredoc'd so CONTEXTS above is the single source of truth.
checks_json=$(printf '%s\n' "${CONTEXTS[@]}" \
  | jq -R . \
  | jq -s --argjson app "$ACTIONS_APP_ID" 'map({context: ., app_id: $app})')

# Every field ticket 01's harness-setup.sh set is repeated here. A PUT to this
# endpoint REPLACES the whole protection object — omitting a field silently
# resets it rather than leaving it alone. Keep the two payloads in sync.
jq -n --argjson checks "$checks_json" '{
  required_status_checks: { strict: false, checks: $checks },
  enforce_admins: true,
  required_pull_request_reviews: {
    required_approving_review_count: 1,
    dismiss_stale_reviews: true
  },
  restrictions: null,
  allow_force_pushes: false,
  allow_deletions: false,
  required_linear_history: false,
  required_conversation_resolution: true
}' | gh api -X PUT "repos/$REPO/branches/main/protection" --input -

echo
echo "== Verifying what GitHub actually stored =="
gh api "repos/$REPO/branches/main/protection" \
  --jq '.required_status_checks.checks[] | "  \(.context)  (app_id \(.app_id))"'

cat <<'NOTE'

== Done ==

Notes on the choices above:

  strict: false
    "Require branches to be up to date before merging" is off. The build agent
    already re-branches from current main on every dispatch and every
    re-dispatch (shared-understanding row 10), so agent PRs are current by
    construction. Turning it on would force a re-run of every check on every
    push to main — pure churn against a reviewer-capacity cap of 2.

  agent-pr-review is required
    Its check means "the review RAN successfully", not "the review approved".
    The workflow exits 0 on a clean run whatever the review found, so the bot
    stays advisory (ADR 0004) while a crashed orchestrator still blocks the
    merge. Do not change the workflow to exit non-zero on findings — that
    silently promotes the bot to a gate.

  harness-scripts-test is required
    It runs render-transcript-test.sh, the guard and mutation-score suites, and
    shellchecks every harness script. Ticket 02's fourth review pass found that
    nothing in CI called that suite: every claim about scrubbed credentials and
    red-on-crash rested on a test someone had to remember to run. Requiring it
    is what stops the harness's own safety net from rotting silently.

  What is NOT here
    Dependency and secrets scanning. shared-understanding row 10 still requires
    them; they were split out to ticket 14 at the owner's direction so ticket 03
    could ship. Add their contexts to CONTEXTS above when 14 lands.

NOTE
