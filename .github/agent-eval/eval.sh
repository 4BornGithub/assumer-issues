#!/usr/bin/env bash
# eval.sh <clone|install|run|publish|summary>: one step of the agent eval (workflow agent-eval.yml).
# This repo is public, so it holds only this generic runner. Everything private stays private:
#   - Assumer is cloned at $REF from the PRIVATE repo 4BornGithub/Assumer into runner temp space;
#   - the harness (bun eval/run.ts) writes results.json, its report and transcripts into runner temp space;
#   - publish scrubs token-like strings and pushes them to the PRIVATE repo 4BornGithub/assumer-releases,
#     branch eval-results, runs/<RUN_KEY>/<OS_LABEL>/<SURFACE>/  (RUN_KEY = <date>-<run id>).
# Every step's output goes to a private log under $LOGS; the workflow prints only ok/failed, and summary writes only
# a counts table (no prompts, code or transcripts) to the job summary.
# Env: GH_TOKEN (PROJECT_TOKEN), EVAL_TOKEN (ASSUMER_EVAL_TOKEN, run step only), REF, SCENARIO, SURFACE, MODEL, RUNS,
#      RUN_KEY, OS_LABEL, JOB_STATUS (publish).
set -uo pipefail

PRIVATE=4BornGithub/assumer-releases
WORK="${RUNNER_TEMP:-/tmp}/agent-eval"
A="$WORK/assumer"
RES="$WORK/res"      # what gets published: results per run, logs, status.json
LOGS="$RES/logs"
mkdir -p "$WORK" "$LOGS"

# Only on a runner (GITHUB_ACTIONS), so a local try of `summary` leaves the machine's git config alone.
if [ "${GITHUB_ACTIONS:-}" = true ]; then
  git config --global core.autocrlf false
  git config --global core.longpaths true
fi
# Auth through an environment-only header, so the token is never written to disk or into a remote URL.
AUTH="AUTHORIZATION: basic $(printf 'x-access-token:%s' "${GH_TOKEN:-}" | base64 | tr -d '\n\r')"
auth() { GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.https://github.com/.extraheader GIT_CONFIG_VALUE_0="$AUTH" "$@"; }

py() { if command -v python3 > /dev/null 2>&1; then python3 "$@"; else python "$@"; fi; }

# clone <repo> <ref> <dir>: a branch or tag is cloned shallow; a full sha is fetched alone (shallow).
clone() {
  auth git clone -q --depth 1 --branch "$2" "https://github.com/4BornGithub/$1.git" "$3" && return 0
  rm -rf "$3"
  git init -q "$3" && auth git -C "$3" fetch -q --depth 1 "https://github.com/4BornGithub/$1.git" "$2" &&
    git -C "$3" checkout -q --detach FETCH_HEAD && [ "$(git -C "$3" rev-parse HEAD)" = "$2" ]
}

step=${1:-}
case "$step" in
  clone)
    {
      clone Assumer "$REF" "$A" || exit 1
      git -C "$A" log -1 --format='%H %s'
      git -C "$A" rev-parse HEAD > "$WORK/sha"
    } >> "$LOGS/clone.txt" 2>&1 || { echo "failed: cannot check out 4BornGithub/Assumer at the given ref"; exit 1; }
    # A clear message for a ref that predates the harness; it names only a path, nothing private.
    [ -f "$A/eval/run.ts" ] || { echo "failed: Assumer at this ref has no eval/run.ts (the eval harness)"; exit 1; }
    echo ok
    ;;

  install)
    {
      # Native install scripts (tree-sitter-*) call node-gyp, which the Windows image does not put on PATH.
      command -v node-gyp > /dev/null 2>&1 || npm i -g node-gyp
      want=$(jq -r .packageManager "$A/package.json" | cut -d@ -f2)
      echo "bun $(bun --version), packageManager bun@$want"
      # ghostty-web is a private GitHub package that bun downloads with GITHUB_TOKEN.
      cd "$A" && GITHUB_TOKEN="$GH_TOKEN" bun install --frozen-lockfile
    } >> "$LOGS/install.txt" 2>&1 && echo ok || { echo failed; exit 1; }
    ;;

  run)
    [[ "${RUNS:-}" =~ ^[1-3]$ ]] || { echo failed; exit 1; }
    [ -n "${EVAL_TOKEN:-}" ] || { echo "failed: ASSUMER_EVAL_TOKEN is empty"; exit 1; }
    # A clean identity: no device login on this machine, so ASSUMER_CONSOLE_TOKEN is the one that signs in
    # (a stored login would win over it, see packages/assumer/src/config/config.ts).
    H="$WORK/home"
    mkdir -p "$H/d" "$H/c" "$H/s" "$H/cache" "$H/AppData/Roaming" "$H/AppData/Local" "$WORK/bin"
    # setup-python on Windows gives python.exe but no python3.exe; the harness may call python3. The copy sits
    # beside python.exe, where the DLLs it loads are.
    if ! command -v python3 > /dev/null 2>&1 && command -v python > /dev/null 2>&1; then
      p=$(command -v python); cp "$p" "$(dirname "$p")/python3.exe" 2>/dev/null || cp "$p" "$WORK/bin/python3"
    fi
    args=(--scenario "$SCENARIO" --surface "$SURFACE")
    # Empty MODEL: the harness's real mode picks the account's default model.
    [ -n "${MODEL:-}" ] && args+=(--model "$MODEL")
    code=0
    for k in $(seq 1 "$RUNS"); do
      out="$RES/run-$k"
      mkdir -p "$out"
      rc=0
      (
        cd "$A" &&
        # The harness gets the eval token only, never the GitHub token.
        env -u GH_TOKEN -u GITHUB_TOKEN -u EVAL_TOKEN -u SCENARIO -u SURFACE -u MODEL -u RUNS -u REF \
          PATH="$WORK/bin:$PATH" \
          ASSUMER_CONSOLE_TOKEN="$EVAL_TOKEN" \
          HOME="$H" USERPROFILE="$H" APPDATA="$H/AppData/Roaming" LOCALAPPDATA="$H/AppData/Local" \
          XDG_DATA_HOME="$H/d" XDG_CONFIG_HOME="$H/c" XDG_STATE_HOME="$H/s" XDG_CACHE_HOME="$H/cache" \
          CI=1 NO_COLOR=1 \
          bun eval/run.ts "${args[@]}" --out "$out"
      ) > "$LOGS/harness-run-$k.txt" 2>&1 || rc=$?
      echo "run-$k exit=$rc" >> "$LOGS/steps.txt"
      [ "$rc" -eq 0 ] || code=$rc
      [ -f "$out/results.json" ] || [ "$code" -ne 0 ] || code=1
    done
    if [ "$code" -eq 0 ]; then echo ok; else echo failed; exit 1; fi
    ;;

  publish)
    [[ "${RUN_KEY:-}" =~ ^[A-Za-z0-9._-]+$ && "${OS_LABEL:-}" =~ ^[A-Za-z0-9._-]+$ && "${SURFACE:-}" =~ ^(cli|tui)$ ]] || exit 1
    jq -n --arg status "${JOB_STATUS:-}" --arg run "${GITHUB_RUN_ID:-}" --arg os "$OS_LABEL" --arg runner_os "${RUNNER_OS:-}" \
      --arg ref "${REF:-}" --arg sha "$(cat "$WORK/sha" 2>/dev/null)" --arg scenario "${SCENARIO:-}" --arg surface "$SURFACE" \
      --arg model "${MODEL:-}" --arg runs "${RUNS:-}" --arg finished "$(date -u +%FT%TZ)" \
      '{status:$status, run_id:$run, os:$os, runner_os:$runner_os, ref:$ref, sha:$sha, scenario:$scenario, surface:$surface,
        model:(if $model == "" then "account default" else $model end), runs:$runs, finished:$finished}' > "$RES/status.json"
    # Scrub before anything leaves the runner: the eval token and GitHub token by value, then token-like strings.
    SCRUB_A="${EVAL_TOKEN:-}" SCRUB_B="${GH_TOKEN:-}" py -I "$(dirname "$0")/scrub.py" "$RES" || exit 1
    # Keep every file under GitHub's 100 MB limit.
    find "$RES" -type f -size +45M -exec sh -c 'tail -c 45000000 "$1" > "$1.tmp" && mv "$1.tmp" "$1"' _ {} \;
    OUT="$WORK/out"
    for i in 1 2 3 4 5 6; do
      rm -rf "$OUT"
      if auth git clone -q --depth 1 --branch eval-results "https://github.com/$PRIVATE.git" "$OUT" 2>/dev/null; then :; else
        rm -rf "$OUT"; git init -q "$OUT" && git -C "$OUT" checkout -q --orphan eval-results
      fi
      dest="$OUT/runs/$RUN_KEY/$OS_LABEL/$SURFACE"
      rm -rf "$dest" && mkdir -p "$dest" && cp -R "$RES/." "$dest/"
      git -C "$OUT" add -A
      git -C "$OUT" -c user.name=Bhautik-10 -c user.email=bhautik.4born.dev@gmail.com \
        commit -qm "agent-eval $RUN_KEY $OS_LABEL $SURFACE" > /dev/null || exit 1
      auth git -C "$OUT" push -q "https://github.com/$PRIVATE.git" HEAD:eval-results > /dev/null 2>&1 && exit 0
      sleep $((i * 4 + RANDOM % 5))
    done
    exit 1
    ;;

  summary)
    # Counts only: scenarios, passed, verified per run. No scenario text, prompts, code or transcripts.
    f="${GITHUB_STEP_SUMMARY:-/dev/stdout}"
    {
      echo "### Agent eval: $OS_LABEL / $SURFACE"
      echo
      echo "| run | scenarios | passed | verified |"
      echo "| --- | ---: | ---: | ---: |"
      for d in "$RES"/run-*; do
        [ -d "$d" ] || continue
        k=${d##*/}
        if [ -f "$d/results.json" ]; then
          jq -r --arg k "$k" '
            (if type == "array" then . else (.results // .scenarios // []) end) as $r
            | [$k, ($r | length),
               ([$r[] | select(.passed == true or .pass == true or .status == "pass" or .status == "passed")] | length),
               ([$r[] | select(.verified == true)] | length)]
            | "| \(.[0]) | \(.[1]) | \(.[2]) | \(.[3]) |"' "$d/results.json" 2>/dev/null || echo "| $k | ? | ? | ? |"
        else
          echo "| $k | no results.json | - | - |"
        fi
      done
      echo
      echo "Full results (private): assumer-releases, branch eval-results, runs/$RUN_KEY/$OS_LABEL/$SURFACE/"
    } >> "$f"
    echo ok
    ;;

  *) exit 1 ;;
esac
