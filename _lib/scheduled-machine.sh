#!/usr/bin/env bash
# Sourced by deploy-fly when `schedule` is set. `flyctl deploy` ignores a
# Machine that `flyctl machine run --schedule` made, and makes a Machine
# without a schedule in its place, so a scheduled app is deployed with
# `flyctl machine update` and `flyctl machine run` instead.
#
#   deploy_scheduled_machine APP FLY_TOML IMAGE SCHEDULE [--env KEY=VALUE]...
#
# Updates each Machine of APP that has a schedule, without starting it. When
# APP has none, makes one with `flyctl machine run`, which also runs it once
# now. The settings come from FLY_TOML: primary_region, the size and memory of
# the first [[vm]], the command of its one [processes] entry, and [env]. The
# --env arguments come after [env], so they win. A Machine reads the secrets
# that are staged when it is updated or made, so stage them first.
#
# check_schedule SCHEDULE fails on a value that Fly does not take, so that the
# action can stop before it stages secrets. Errors via `return 1`, as in
# load-secrets.sh.

check_schedule() {
  case "$1" in
    hourly | daily | weekly | monthly) ;;
    *)
      echo "::error::schedule must be hourly, daily, weekly or monthly, not '${1}'" >&2
      return 1
      ;;
  esac
}

deploy_scheduled_machine() {
  local app=$1 toml=$2 image=$3 schedule=$4
  shift 4
  local config command machines ids id region size memory line
  local -a settings words

  config=$(flyctl config show --local --config "$toml") || return 1
  if [ "$(jq '.processes // {} | length' <<<"$config")" -gt 1 ]; then
    echo "::error::${toml} has more than one [processes] entry. A scheduled Machine runs one command." >&2
    return 1
  fi
  command=$(jq -r '.processes // {} | to_entries[0].value // empty' <<<"$config")
  # `machine run` takes the command as separate words, and the action splits it
  # on spaces, so a quote or a backslash would reach the Machine as is.
  if [[ "$command" == *[\"\'\\]* ]]; then
    echo "::error::the [processes] command of ${toml} has a quote or a backslash. Use a command without them, or the CMD of the image." >&2
    return 1
  fi
  read -r -a words <<<"$command"

  settings=(--schedule "$schedule" --restart no)
  size=$(jq -r '.vm[0].size // empty' <<<"$config")
  memory=$(jq -r '.vm[0].memory // empty' <<<"$config")
  if [ -n "$size" ]; then settings+=(--vm-size "$size"); fi
  if [ -n "$memory" ]; then settings+=(--vm-memory "$memory"); fi
  while IFS= read -r line; do
    settings+=(--env "$line")
  done < <(jq -r '.env // {} | to_entries[] | "\(.key)=\(.value)"' <<<"$config")
  settings+=("$@")

  machines=$(flyctl machine list --app "$app" --json) || return 1
  if ! jq -e 'type == "array"' <<<"$machines" >/dev/null; then
    echo "::error::flyctl machine list did not return a list of Machines" >&2
    return 1
  fi
  ids=$(jq -r '.[] | select((.config.schedule // "") != "") | .id' <<<"$machines")

  if [ -z "$ids" ]; then
    region=$(jq -r '.primary_region // empty' <<<"$config")
    if [ -n "$region" ]; then settings+=(--region "$region"); fi
    echo "${app} has no scheduled Machine. Making one, which runs once now."
    # `--` keeps a word of the command such as `-m` from being read as a flag.
    flyctl machine run --app "$app" "${settings[@]}" -- "$image" "${words[@]}" || return 1
    return 0
  fi

  if [ -n "$command" ]; then settings+=(--command "$command"); fi
  for id in $ids; do
    echo "Updating scheduled Machine ${id}"
    flyctl machine update "$id" --app "$app" --image "$image" "${settings[@]}" --skip-start --yes || return 1
  done
}
