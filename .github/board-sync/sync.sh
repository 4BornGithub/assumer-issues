#!/usr/bin/env bash
# Board sync for project users/4BornGithub/projects/26. Runs in the public assumer-issues repo; everything it
# reads or writes lives in the private repo 4BornGithub/assumer-releases:
#   branch board-requests  requests/<id>.json  one request each, e.g. {"issue": 465, "status": "Done – not deployed"}
#                          (written by Claude; every action is listed above apply_request below)
#   branch board-sync      board.json, board.md, fields.json, status.json, results/<id>.json   (written here)
# A request is applied once: its result file marks it done. Column names match ignoring case, spaces and dashes.
# GH_TOKEN: classic token with the `project` and `repo` scopes (secret PROJECT_TOKEN). Nothing is printed.
set -uo pipefail

OWNER=4BornGithub
NUMBER=26
PRIVATE=4BornGithub/assumer-releases
WORK=$(mktemp -d)
REMOTE="https://x-access-token:${GH_TOKEN}@github.com/${PRIVATE}.git"
NOW=$(date -u +%FT%TZ)
# The id Claude sends with a dispatch, echoed in status.json so it can tell its own run has finished.
REQUEST_ID=$(jq -r '.client_payload.request_id // empty' "${GITHUB_EVENT_PATH:-/dev/null}" 2>/dev/null)

git config --global user.name "Bhautik-10"
git config --global user.email "bhautik.4born.dev@gmail.com"

# Snapshot branch (created on first run).
if git clone -q --depth 1 --branch board-sync "$REMOTE" "$WORK/sync" 2>/dev/null; then :; else
  git init -q "$WORK/sync" && git -C "$WORK/sync" checkout -q --orphan board-sync && git -C "$WORK/sync" remote add origin "$REMOTE"
fi
OUT=$WORK/sync
mkdir -p "$OUT/results"

finish() {
  jq -n --argjson ok "$1" --arg message "$2" --arg at "$NOW" --arg project "${PROJECT_TITLE:-}" \
    --arg request_id "${REQUEST_ID:-}" --arg trigger "${GITHUB_EVENT_NAME:-local}" \
    '{ok:$ok, message:$message, project:$project, checked_at:$at, request_id:$request_id, trigger:$trigger}' > "$OUT/status.json"
  git -C "$OUT" add -A
  git -C "$OUT" commit -qm "board snapshot $NOW" || exit 0
  for attempt in 1 2 3; do
    git -C "$OUT" push -q origin HEAD:board-sync && exit 0
    git -C "$OUT" pull -q --rebase origin board-sync
  done
  exit 1
}

[ -n "${GH_TOKEN:-}" ] || finish false "PROJECT_TOKEN secret is empty or missing"
gh api user > /dev/null || finish false "token rejected by GitHub"

META=$(gh api graphql -f login="$OWNER" -F number="$NUMBER" -f query='
  query($login:String!, $number:Int!) {
    user(login:$login) { projectV2(number:$number) {
      id title url
      fields(first:50) { nodes { ... on ProjectV2SingleSelectField { id name options { id name } } } }
    } }
  }') || finish false "cannot read project $NUMBER (does the token have the project scope?)"
PROJECT_ID=$(jq -r '.data.user.projectV2.id // empty' <<<"$META")
[ -n "$PROJECT_ID" ] || finish false "project $NUMBER not found for $OWNER"
PROJECT_TITLE=$(jq -r '.data.user.projectV2.title' <<<"$META")
jq '.data.user.projectV2 | {title, url, fields: [.fields.nodes[] | select(.name)]}' <<<"$META" > "$OUT/fields.json"
STATUS_FIELD=$(jq -r '.fields[] | select(.name=="Status") | .id' "$OUT/fields.json")

# Reads every card. A page is retried when GitHub answers with an error, and the snapshot is only replaced when the
# number of cards read equals the board's own totalCount, so a partial read never looks like a complete board.
export_items() {
  local after=null page total="" attempt
  : > "$WORK/items.ndjson"
  while :; do
    for attempt in 1 2 3 4; do
      page=$(gh api graphql -f login="$OWNER" -F number="$NUMBER" -F after="$after" -f query='
        query($login:String!, $number:Int!, $after:String) {
          user(login:$login) { projectV2(number:$number) { items(first:100, after:$after) {
            totalCount
            pageInfo { hasNextPage endCursor }
            nodes {
              id updatedAt
              status: fieldValueByName(name:"Status") { ... on ProjectV2ItemFieldSingleSelectValue { name } }
              content {
                __typename
                ... on Issue { number title state url repository { nameWithOwner } assignees(first:5) { nodes { login } } labels(first:20) { nodes { name } } }
                ... on PullRequest { number title state url repository { nameWithOwner } }
                ... on DraftIssue { title }
              }
            }
          } } }
        }') && jq -e '.data.user.projectV2.items.nodes | type == "array"' <<<"$page" > /dev/null && break
      page=""
      sleep $((attempt * 5))
    done
    [ -n "$page" ] || { echo "a page failed 4 times" > "$WORK/why"; return 1; }
    # A card whose content the token cannot read comes back with a partial error; the count check below still
    # guarantees nothing was skipped. The error's type is kept for the status line (no private text).
    jq -r '.errors[]? | "\(.type // "error") at \((.path // []) | map(tostring) | join("."))"' <<<"$page" >> "$WORK/partial-errors"
    total=$(jq -r '.data.user.projectV2.items.totalCount' <<<"$page")
    jq -c '.data.user.projectV2.items.nodes[] | {
        item_id: .id, status: (.status.name // "No status"), type: .content.__typename, number: .content.number,
        repo: .content.repository.nameWithOwner, title: .content.title, state: .content.state, url: .content.url,
        assignees: [.content.assignees.nodes[]?.login], labels: [.content.labels.nodes[]?.name], updated_at: .updatedAt }' \
      <<<"$page" >> "$WORK/items.ndjson" || return 1
    [ "$(jq -r '.data.user.projectV2.items.pageInfo.hasNextPage' <<<"$page")" = true ] || break
    after=$(jq -r '.data.user.projectV2.items.pageInfo.endCursor' <<<"$page")
  done
  # An empty answer (totalCount missing or 0) is a GitHub glitch, never a real board: it must not replace the snapshot.
  case "$total" in ''|null|0) echo "GitHub answered with an empty board" > "$WORK/why"; return 1 ;; esac
  [ "$(wc -l < "$WORK/items.ndjson")" -eq "$total" ] || { echo "read $(wc -l < "$WORK/items.ndjson") of $total; errors: $(sort "$WORK/partial-errors" 2>/dev/null | uniq -c | tr -s ' ' | tr '\n' ',' | cut -c1-300)" > "$WORK/why"; return 1; }
  jq -s 'sort_by(.status, -(.number // 0))' "$WORK/items.ndjson" > "$OUT/board.json"
}

read_board() { local n; for n in 1 2 3; do export_items && return 0; sleep $((n * 10)); done; return 1; }
# A failed read keeps the previous snapshot, but moves still go through: a card not found in the snapshot is
# looked up with addProjectV2ItemById, which returns the existing item.
READ_FAILED=""
read_board || {
  # Say why, without printing anything private: the GraphQL rate limit is the usual cause on busy days.
  RATE=$(gh api graphql -f query='query { rateLimit { remaining resetAt } }' --jq '"\(.data.rateLimit.remaining) points left, resets \(.data.rateLimit.resetAt)"' 2>/dev/null || echo "rate limit unknown")
  READ_FAILED="could not read the whole board ($(cat "$WORK/why" 2>/dev/null || echo unknown); $RATE); the previous snapshot is kept"
}

# Apply new requests. Each file in board-requests/requests/<id>.json is one request; "action" picks what it does and
# defaults to "status", so the older {"issue": N, "status": "..."} files work as before. Requests run in file-name
# order (start ids with a UTC timestamp). Issues are always in $PRIVATE. Every request gets results/<id>.json.
#   status    {"issue":N, "status":"In Progress"}                       move the card (adds it to the board first)
#   add       {"issue":N, "status":"..."?}                              put the issue on the board
#   remove    {"issue":N}                                               take the card off the board; the issue stays
#   create    {"title":"...", "body":"..."?, "labels":[]?, "assignees":[]?, "status":"..."?}   new issue on the board
#   update    {"issue":N, "title"?, "body"?, "state":"open|closed"?, "state_reason":"completed|not_planned"?}
#   assign    {"issue":N, "assignees":["login"]}     unassign  {"issue":N, "assignees":["login"]}
#   label     {"issue":N, "add":["bug"]?, "remove":["ui/ux"]?}
#   comment   {"issue":N, "body":"..."}
#   delete    {"issue":N, "confirm":"delete-N"}     deletes the issue for good (needs admin on $PRIVATE); refused
#                                                   unless confirm names the same issue
norm() { tr '[:upper:]' '[:lower:]' <<<"$1" | tr -cd 'a-z0-9'; }
status_option() {
  jq -r '.fields[] | select(.name=="Status") | .options[] | "\(.id)\t\(.name)"' "$OUT/fields.json" |
    while IFS=$'\t' read -r oid oname; do [ "$(norm "$oname")" = "$(norm "$1")" ] && echo "$oid" && break; done
}
# The card of an issue: from the snapshot, else added (addProjectV2ItemById returns the existing card if there is one).
card_of() {
  local item node
  item=$(jq -r --argjson n "$1" --arg r "$PRIVATE" '.[] | select(.number==$n and ((.repo // "")|ascii_downcase)==($r|ascii_downcase)) | .item_id' "$OUT/board.json" 2>/dev/null | head -1)
  [ -n "$item" ] && { echo "$item"; return 0; }
  node=$(gh api "repos/$PRIVATE/issues/$1" --jq .node_id) || return 1
  gh api graphql -f p="$PROJECT_ID" -f c="$node" -f query='
    mutation($p:ID!, $c:ID!) { addProjectV2ItemById(input:{projectId:$p, contentId:$c}) { item { id } } }' \
    --jq '.data.addProjectV2ItemById.item.id'
}
set_status() {
  local option item
  option=$(status_option "$2"); [ -n "$option" ] || { echo "the board has no column named '$2'"; return 1; }
  item=$(card_of "$1") && [ -n "$item" ] || { echo "issue #$1 not found or could not be added to the board"; return 1; }
  gh api graphql -f p="$PROJECT_ID" -f i="$item" -f f="$STATUS_FIELD" -f o="$option" -f query='
    mutation($p:ID!, $i:ID!, $f:ID!, $o:String!) {
      updateProjectV2ItemFieldValue(input:{projectId:$p, itemId:$i, fieldId:$f, value:{singleSelectOptionId:$o}}) { projectV2Item { id } }
    }' > /dev/null || { echo "GitHub refused the move"; return 1; }
}
apply_request() {
  local f=$1 action issue number node item msg
  action=$(jq -r '.action // "status"' "$f")
  issue=$(jq -r '.issue // empty' "$f")
  case "$action" in create) ;; *) [[ "$issue" =~ ^[0-9]+$ ]] || { echo "\"issue\" must be an issue number"; return 1; } ;; esac
  case "$action" in
    status)
      set_status "$issue" "$(jq -r '.status // empty' "$f")" || return 1
      echo "moved" ;;
    add)
      card_of "$issue" > /dev/null || { echo "issue #$issue not found"; return 1; }
      if [ -n "$(jq -r '.status // empty' "$f")" ]; then set_status "$issue" "$(jq -r '.status' "$f")" || return 1; fi
      echo "added" ;;
    remove)
      item=$(jq -r --argjson n "$issue" --arg r "$PRIVATE" '.[] | select(.number==$n and ((.repo // "")|ascii_downcase)==($r|ascii_downcase)) | .item_id' "$OUT/board.json" | head -1)
      [ -n "$item" ] || { echo "issue #$issue is not on the board"; return 1; }
      gh api graphql -f p="$PROJECT_ID" -f i="$item" -f query='
        mutation($p:ID!, $i:ID!) { deleteProjectV2Item(input:{projectId:$p, itemId:$i}) { deletedItemId } }' > /dev/null ||
        { echo "GitHub refused to remove the card"; return 1; }
      echo "removed from the board" ;;
    create)
      [ -n "$(jq -r '.title // empty' "$f")" ] || { echo "\"title\" is required"; return 1; }
      number=$(jq '{title, body: (.body // ""), labels: (.labels // []), assignees: (.assignees // [])}' "$f" |
        gh api "repos/$PRIVATE/issues" --method POST --input - --jq .number) || { echo "GitHub refused to create the issue"; return 1; }
      echo "$number" > "$WORK/created"
      if [ -n "$(jq -r '.status // empty' "$f")" ]; then
        msg=$(set_status "$number" "$(jq -r '.status' "$f")") || { echo "created #$number but: $msg"; return 1; }
      else
        card_of "$number" > /dev/null || { echo "created #$number but could not add it to the board"; return 1; }
      fi
      echo "created #$number" ;;
    update)
      jq -e 'has("title") or has("body") or has("state")' "$f" > /dev/null || { echo "nothing to update"; return 1; }
      jq '{title, body, state, state_reason} | with_entries(select(.value != null))' "$f" |
        gh api "repos/$PRIVATE/issues/$issue" --method PATCH --input - > /dev/null || { echo "GitHub refused the update"; return 1; }
      echo "updated" ;;
    assign|unassign)
      jq -e '.assignees | type == "array" and length > 0' "$f" > /dev/null || { echo "\"assignees\" must list at least one login"; return 1; }
      if [ "$action" = assign ]; then
        # GitHub answers an assign with success, echoing the logins, but drops one without access to the repository.
        missed=""
        for login in $(jq -r '.assignees[] | @uri' "$f"); do
          gh api "repos/$PRIVATE/assignees/$login" > /dev/null 2>&1 || missed="$missed${missed:+, }$(jq -rn --arg l "$login" '$l | @text')"
        done
        [ -z "$missed" ] || { echo "not assigned: $missed cannot be assigned in $PRIVATE (no access to the repository)"; return 1; }
      fi
      jq '{assignees}' "$f" | gh api "repos/$PRIVATE/issues/$issue/assignees" --method "$([ "$action" = assign ] && echo POST || echo DELETE)" --input - > /dev/null ||
        { echo "GitHub refused to $action"; return 1; }
      # The answer is not proof: read the issue back.
      now=$(gh api "repos/$PRIVATE/issues/$issue" --jq '[.assignees[].login | ascii_downcase]') || { echo "${action}ed, but could not read the issue back"; return 1; }
      missed=$(jq -r --argjson now "$now" --arg a "$action" '[.assignees[] | select((ascii_downcase) as $l | ($now | index($l)) == null)] as $absent
        | [.assignees[] | select((ascii_downcase) as $l | ($now | index($l)) != null)] as $present
        | (if $a == "assign" then $absent else $present end) | join(", ")' "$f")
      [ -z "$missed" ] || { [ "$action" = assign ] && echo "not assigned: $missed" || echo "still assigned: $missed"; return 1; }
      echo "${action}ed" ;;
    label)
      if jq -e '(.add // []) | length > 0' "$f" > /dev/null; then
        jq '{labels: .add}' "$f" | gh api "repos/$PRIVATE/issues/$issue/labels" --method POST --input - > /dev/null || { echo "GitHub refused to add the labels"; return 1; }
      fi
      for name in $(jq -r '(.remove // [])[] | @uri' "$f"); do
        gh api "repos/$PRIVATE/issues/$issue/labels/$name" --method DELETE > /dev/null 2>&1 || true
      done
      echo "labels changed" ;;
    comment)
      [ -n "$(jq -r '.body // empty' "$f")" ] || { echo "\"body\" is required"; return 1; }
      jq '{body}' "$f" | gh api "repos/$PRIVATE/issues/$issue/comments" --method POST --input - > /dev/null || { echo "GitHub refused the comment"; return 1; }
      echo "commented" ;;
    delete)
      [ "$(jq -r '.confirm // empty' "$f")" = "delete-$issue" ] || { echo "refused: \"confirm\" must be \"delete-$issue\""; return 1; }
      node=$(gh api "repos/$PRIVATE/issues/$issue" --jq .node_id) || { echo "issue #$issue not found"; return 1; }
      gh api graphql -f i="$node" -f query='mutation($i:ID!) { deleteIssue(input:{issueId:$i}) { clientMutationId } }' > /dev/null ||
        { echo "GitHub refused to delete #$issue (the token needs admin on the repository)"; return 1; }
      echo "deleted #$issue" ;;
    *) echo "unknown action '$action'"; return 1 ;;
  esac
}

if git clone -q --depth 1 --branch board-requests "$REMOTE" "$WORK/req" 2>/dev/null; then
  changed=0
  for f in "$WORK"/req/requests/*.json; do
    [ -e "$f" ] || continue
    id=$(basename "$f" .json)
    [ -e "$OUT/results/$id.json" ] && continue
    rm -f "$WORK/created"
    if ! jq -e 'type == "object"' "$f" > /dev/null 2>&1; then ok=false; message="not a JSON object"
    else
      out=$(apply_request "$f" 2>/dev/null); rc=$?
      message=$(tail -n 1 <<<"$out")
      if [ "$rc" -eq 0 ]; then ok=true; changed=$((changed + 1)); else ok=false; fi
    fi
    # "created" may hold the new issue's number even when a later step of the request failed.
    jq -n --arg id "$id" --slurpfile req "$f" --argjson ok "$ok" --arg message "${message:-failed}" --arg at "$NOW" \
      --arg created "$(cat "$WORK/created" 2>/dev/null)" \
      '{id:$id, action:($req[0].action // "status"), issue:($req[0].issue // (if $created != "" then ($created|tonumber) else null end)),
        status:$req[0].status, ok:$ok, message:$message, at:$at}' > "$OUT/results/$id.json"
  done
  [ "$changed" -gt 0 ] && [ -z "$READ_FAILED" ] && { read_board || finish false "changed cards but could not re-read the board"; }
fi

{
  echo "# $PROJECT_TITLE"
  echo
  echo "Snapshot $NOW. $(jq length "$OUT/board.json") cards."
  echo
  echo "| Status | Cards |"
  echo "|---|---|"
  jq -r 'group_by(.status)[] | "| \(.[0].status) | \(length) |"' "$OUT/board.json"
  jq -r 'group_by(.status)[] | "\n## \(.[0].status) (\(length))\n", (.[] | "- #\(.number // "-") \(.title)\(if (.assignees|length)>0 then " (" + (.assignees|join(", ")) + ")" else "" end)")' "$OUT/board.json"
} > "$OUT/board.md"

[ -n "$READ_FAILED" ] && finish false "$READ_FAILED"
finish true "read $(jq length "$OUT/board.json") cards$( [ -s "$WORK/partial-errors" ] && echo "; partial errors: $(sort "$WORK/partial-errors" | uniq -c | tr -s ' ' | tr '\n' ',')" )"
