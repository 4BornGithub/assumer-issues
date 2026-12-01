# Agent eval workflow

`.github/workflows/agent-eval.yml` runs Assumer's real-user evaluation (`bun eval/run.ts` in the private repo
`4BornGithub/Assumer`) against a **real model**. It signs in to `https://console.assumer.in` with an Assumer CI token,
drives the CLI and/or TUI through each scenario, and saves what happened.

What one run does:

1. Checks that the secrets exist, validates the inputs and builds the job matrix.
2. For each runner and surface: clones Assumer at `ref` with `PROJECT_TOKEN`, runs `bun install`, then runs
   `bun eval/run.ts --scenario <scenario> --surface <cli|tui> [--model <model>] --out <dir>` `runs` times. The harness
   gets the CI token as `ASSUMER_CONSOLE_TOKEN` in a fresh, empty home directory (no stored login), and never sees the
   GitHub token.
3. Scrubs token-like strings (the two secrets by value, bearer headers, GitHub/npm/`sk-` keys, JWTs, 43-character
   console tokens) from every file, then pushes `results.json`, the report, the transcripts and the logs to the private
   repo. Nothing is uploaded as an artifact.
4. Writes a counts table (scenarios / passed / verified per run) to the job summary. No prompts, code or transcripts.

The public log shows only step names and `ok` / `failed`. Only accounts with write access to this repo can start it;
it has no `pull_request`, `issues`, comment or schedule trigger.

## The one secret to add

`ASSUMER_EVAL_TOKEN`: an Assumer **CI token** for an account whose plan can run the model you choose (the account's
default model when `model` is empty).

1. Sign in to the Assumer dashboard in a browser, open **Sign-ins**, and create a CI token (name it e.g.
   `assumer-issues agent eval`, expiry 1 to 365 days). It is shown once.
2. Add it to this repo: Settings > Secrets and variables > Actions > New repository secret, name
   `ASSUMER_EVAL_TOKEN`. Or: `gh secret set ASSUMER_EVAL_TOKEN --repo 4BornGithub/assumer-issues` and paste it.

`PROJECT_TOKEN` (already used by the other workflows) must keep read access to `4BornGithub/Assumer` and write access to
`4BornGithub/assumer-releases`. A CI token cannot be renewed: when it expires, or is revoked on the Sign-ins page,
create a new one and replace the secret.

## Inputs

| input | values | default |
| --- | --- | --- |
| `scenario` | a scenario id, or `all` | `all` |
| `surface` | `cli`, `tui`, `both` | `cli` |
| `model` | `provider/model`; empty = the account's default | empty |
| `ref` | Assumer branch, tag or full sha (must contain `eval/run.ts`) | `main` |
| `runs` | `1`, `2`, `3` runs per scenario, to spot flaky scenarios | `1` |
| `os` | `ubuntu`, or `ubuntu+macos+windows` (macOS and Windows run the CLI surface only) | `ubuntu` |

## Trigger it

The workflow must be on this repo's default branch (`main`) before it can be dispatched.

```sh
gh api -X POST repos/4BornGithub/assumer-issues/actions/workflows/agent-eval.yml/dispatches \
  -f ref=main \
  -f 'inputs[scenario]=all' -f 'inputs[surface]=both' -f 'inputs[model]=' \
  -f 'inputs[ref]=main' -f 'inputs[runs]=1' -f 'inputs[os]=ubuntu'
```

Or from the Actions tab: Agent eval > Run workflow. Runs share one concurrency group, so a second dispatch waits for the
first (and a third replaces the waiting one); nothing is cancelled mid-run. Each job stops after 90 minutes.

## Where results land

Private repo `4BornGithub/assumer-releases`, branch `eval-results` (created by the first run):

```
runs/<YYYY-MM-DD>-<run id>/<os>/<surface>/
  status.json              job status, ref, sha, scenario, surface, model, runs
  run-1/ run-2/ run-3/     what the harness wrote to --out: results.json, the markdown report, transcripts
  logs/                    clone.txt, install.txt, harness-run-<k>.txt, steps.txt
```

```sh
gh api "repos/4BornGithub/assumer-releases/contents/runs?ref=eval-results" --jq '.[].name'
```

## Cost

Every run calls a real model through the account behind `ASSUMER_EVAL_TOKEN` and uses that account's plan quota or
credit, for every scenario × surface × runner × run. `scenario=all`, `surface=both`, `os=ubuntu+macos+windows` and
`runs=3` is the most expensive combination (4 jobs × 3 runs of every scenario); start with one scenario, `cli`,
`ubuntu`, `runs=1`. GitHub Actions minutes are also used (macOS minutes cost the most on private billing; this repo is
public, so its hosted runners are free).
