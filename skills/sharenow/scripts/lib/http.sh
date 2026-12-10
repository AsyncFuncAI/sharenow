# http.sh: shared HTTP response handling for the sharenow skill scripts.
#
# This file is SOURCED, not executed. Every sharenow script computes its own
# SCRIPT_DIR and sources this as "$SCRIPT_DIR/lib/http.sh" AFTER it has defined
# the two symbols this code depends on:
#   - JQ_BIN : path to the jq binary (bundled or system)
#   - die    : die() { echo "error: $1" >&2; exit 1; }
#
# The whole scripts/ directory ships together in every skill layout, so the
# SCRIPT_DIR-relative path resolves in both the repo and an installed skill.
# There are no repo-root-relative paths here by design.
#
# What it factors out: the identical "curl wrote the body to a temp file and told
# me the status code; now surface a clean error or return the body" tail shared
# by the installed API helpers. Each script keeps its own curl call because its
# headers and authorization differ; only this response tail is shared.
#
# Always use `.error // .message // empty` so every helper surfaces either common
# server error shape before falling back to the raw response body.

# http_print_upgrade [body_file]
#   When an error envelope carries an upgrade link, print "Upgrade: <url>" to
#   stderr so the agent can pass it to its user. Reads the file, or stdin when
#   no file is given (publish.sh holds its response in a variable). Accepts the
#   top-level `upgrade_url` and the `details.upgradeUrl` some products send.
#   Prints only a single-line https URL, and never fails the caller.
http_print_upgrade() {
  local upgrade
  upgrade=$("$JQ_BIN" -r '(.upgrade_url? // .details.upgradeUrl? // .error.details.upgradeUrl? // empty)
    | select(type == "string" and test("^https://[^[:space:]]+$"))' "$@" 2>/dev/null || true)
  [[ -z "$upgrade" ]] || echo "Upgrade: $upgrade" >&2
  return 0
}

# http_handle_response <http_status> <body_tmp_file>
#   On a 2xx: print the body verbatim to stdout, remove the temp file, return 0.
#   On a non-2xx: extract a human error (prefer JSON .error, then .message, else
#   the raw body), render any .details.candidates list to stderr, print the
#   upgrade link when the refusal carries one, remove the temp file, and exit
#   nonzero via die (or a candidates-specific exit 1). The temp file is removed
#   on every path.
http_handle_response() {
  local code="$1" tmp="$2"
  if [[ "$code" -lt 200 || "$code" -ge 300 ]]; then
    local err candidates limit_line
    err=$("$JQ_BIN" -r '.error // .message // empty' "$tmp" 2>/dev/null || true)
    [[ -n "$err" ]] || err="$(cat "$tmp")"
    candidates=$("$JQ_BIN" -r '.details.candidates // [] | .[]' "$tmp" 2>/dev/null || true)
    # A limit_exceeded envelope carries the numbers that answer "which quota,
    # how much, and when does it reset" - surface them instead of dropping them.
    # Refusals differ: the name is `metric` or `resource`; `used`, `included`,
    # `reserved` and `requested` come when they apply; only a metered allowance
    # has `resetAt` (epoch seconds), so only it says "this period; resets".
    # Print whatever is there, never "null", and a name only when it is one word.
    limit_line=$("$JQ_BIN" -r 'select(.details.reason? == "limit_exceeded") | .details
      | ([.metric, .resource] | map(select(type == "string" and length > 0 and (test("[^A-Za-z0-9_.-]") | not))) | first) as $name
      | ((.used | numbers) // null) as $used
      | ((.included | numbers) // null) as $included
      | (if $used != null and $included != null then "\($used) used of \($included)"
         elif $used != null then "\($used) used"
         elif $included != null then "\($included) included"
         else null end) as $count
      | ([(.reserved | numbers | "\(.) reserved"), (.requested | numbers | "\(.) requested")] | join(", ")) as $more
      | ((.resetAt | numbers | try todate catch null) // null) as $reset
      | select($name != null or $count != null)
      | "quota: \([$name, $count] | map(select(. != null)) | join(": "))"
        + (if $more == "" then "" else " (\($more))" end)
        + (if $reset == null then "" else " this period; resets \($reset)" end)' "$tmp" 2>/dev/null || true)
    [[ -z "$limit_line" ]] || echo "$limit_line" >&2
    http_print_upgrade "$tmp"
    rm -f "$tmp"
    if [[ -n "$candidates" ]]; then
      echo "error: HTTP $code: $err" >&2
      echo "candidates:" >&2
      while IFS= read -r c; do
        [[ -n "$c" ]] || continue
        echo "  $c" >&2
      done <<< "$candidates"
      exit 1
    fi
    die "HTTP $code: $err"
  fi
  cat "$tmp"
  rm -f "$tmp"
}
