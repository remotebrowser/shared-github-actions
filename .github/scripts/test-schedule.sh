#!/usr/bin/env bash
# Sources _lib/scheduled-machine.sh with a stub `flyctl`, and checks that a
# scheduled app gets `machine update` for each Machine that has a schedule, or
# one `machine run` when it has none, with the settings of its fly.toml.
#
#   .github/scripts/test-schedule.sh

set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)

failures=0
pass() { printf 'ok    %s\n' "$1"; }
fail() {
  printf 'FAIL  %s\n' "$1"
  printf '        want %q\n        got  %q\n' "$2" "$3"
  failures=$((failures + 1))
}
check() {
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "$2" "$3"; fi
}
contains() {
  if [[ "$3" == *"$2"* ]]; then pass "$1"; else fail "$1" "*$2*" "$3"; fi
}

workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT

# The stub answers `config show` from config.json and `machine list` from
# machines.json, and logs each machine call with its arguments quoted.
mkdir -p "$workdir/bin"
cat >"$workdir/bin/flyctl" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "config show") cat "$FLY_STUB_DIR/config.json" ;;
  "machine list") cat "$FLY_STUB_DIR/machines.json" ;;
  "machine run" | "machine update")
    line=$(printf '%q ' "$@")
    printf '%s\n' "${line% }" >>"$FLY_STUB_DIR/calls"
    ;;
  *)
    echo "stub flyctl: unexpected arguments: $*" >&2
    exit 2
    ;;
esac
EOF
chmod +x "$workdir/bin/flyctl"

job_config='{
  "app": "example-job",
  "primary_region": "sjc",
  "env": {"BUCKET": "example"},
  "processes": {"app": "python -m example.job"},
  "vm": [{"size": "shared-cpu-2x", "memory": "2gb"}]
}'
image=registry.fly.io/example-job:git-abc

# Sources scheduled-machine.sh in a child bash and calls the given function, and
# leaves its exit status in status, its stderr in err, and the machine calls in calls.
deploy() {
  printf '%s' "$1" >"$workdir/config.json"
  printf '%s' "$2" >"$workdir/machines.json"
  shift 2
  rm -f "$workdir/calls"
  set +e
  # shellcheck disable=SC2016  # the child bash expands $1 and $@
  env FLY_STUB_DIR="$workdir" PATH="$workdir/bin:$PATH" \
    bash -c 'set -euo pipefail; . "$1"; shift; "$@"' _ "$repo_root/_lib/scheduled-machine.sh" "$@" \
    >/dev/null 2>"$workdir/err"
  status=$?
  set -e
  err=$(cat "$workdir/err")
  calls=$(cat "$workdir/calls" 2>/dev/null || true)
}

echo "== an app with no scheduled Machine gets one =="

deploy "$job_config" '[{"id": "web1", "config": {}}]' \
  deploy_scheduled_machine example-job fly.toml "$image" hourly --env GIT_REV=abc
check "exit status" 0 "$status"
check "one machine run with the settings of fly.toml" \
  "machine run --app example-job --schedule hourly --restart no --vm-size shared-cpu-2x --vm-memory 2gb --env BUCKET=example --env GIT_REV=abc --region sjc -- $image python -m example.job" \
  "$calls"

echo
echo "== each scheduled Machine is updated, and no other =="

deploy "$job_config" '[{"id": "job1", "config": {"schedule": "hourly"}}, {"id": "web1", "config": {}}, {"id": "job2", "config": {"schedule": "daily"}}]' \
  deploy_scheduled_machine example-job fly.toml "$image" hourly --env GIT_REV=abc
check "exit status" 0 "$status"
check "one update for each scheduled Machine, without a start" \
  "machine update job1 --app example-job --image $image --schedule hourly --restart no --vm-size shared-cpu-2x --vm-memory 2gb --env BUCKET=example --env GIT_REV=abc --command python\\ -m\\ example.job --skip-start --yes
machine update job2 --app example-job --image $image --schedule hourly --restart no --vm-size shared-cpu-2x --vm-memory 2gb --env BUCKET=example --env GIT_REV=abc --command python\\ -m\\ example.job --skip-start --yes" \
  "$calls"

echo
echo "== a fly.toml with no [processes] and no [[vm]] keeps the image command =="

deploy '{"app": "example-job"}' '[{"id": "job1", "config": {"schedule": "hourly"}}]' \
  deploy_scheduled_machine example-job fly.toml "$image" weekly
check "exit status" 0 "$status"
check "no --command, size or memory" \
  "machine update job1 --app example-job --image $image --schedule weekly --restart no --skip-start --yes" \
  "$calls"
deploy '{"app": "example-job"}' '[]' deploy_scheduled_machine example-job fly.toml "$image" weekly
check "a new Machine gets no command words" \
  "machine run --app example-job --schedule weekly --restart no -- $image" "$calls"

echo
echo "== a fly.toml that the action cannot follow stops it before a machine call =="

deploy '{"processes": {"a": "one", "b": "two"}}' '[]' \
  deploy_scheduled_machine example-job fly.toml "$image" hourly
check "two processes: exit status is not zero" 1 "$((status != 0))"
contains "two processes: the error names them" "more than one [processes] entry" "$err"
check "two processes: no machine call" "" "$calls"

deploy '{"processes": {"app": "sh -c \"echo hi\""}}' '[]' \
  deploy_scheduled_machine example-job fly.toml "$image" hourly
check "a quote: exit status is not zero" 1 "$((status != 0))"
contains "a quote: the error names it" "has a quote or a backslash" "$err"
check "a quote: no machine call" "" "$calls"

deploy "$job_config" '{"error": "not found"}' \
  deploy_scheduled_machine example-job fly.toml "$image" hourly
check "a bad machine list: exit status is not zero" 1 "$((status != 0))"
check "a bad machine list: no machine call" "" "$calls"

echo
echo "== check_schedule takes only the intervals of Fly =="

for schedule in hourly daily weekly monthly; do
  deploy '{}' '[]' check_schedule "$schedule"
  check "$schedule is taken" 0 "$status"
done
deploy '{}' '[]' check_schedule '*/5 * * * *'
check "a cron line is refused" 1 "$((status != 0))"
contains "the error names the intervals" "hourly, daily, weekly or monthly" "$err"

echo
if [ "$failures" -gt 0 ]; then
  echo "$failures check(s) failed"
  exit 1
fi
echo "all checks passed"
