#!/usr/bin/env bash
# ha-tools.sh - helpers for the ASHP entity rename. Run from /config.
# Read-only, except: snapshot (copies files) and apply-map --apply (edits files).
set -euo pipefail
export LC_ALL=C

CFG="${HA_CONFIG:-/config}"
ST="$CFG/.storage"

usage() {
  cat <<'EOF'
Usage: ha-tools.sh <command> [args]
  snapshot <label>                        Copy registry, dashboard and helper files to backups/
  names <entity_id>                       Device name, area and name overrides for that entity's device
  refs <pattern> [path ...]               Find references in files and the registry (regex)
  helpers [pattern]                       List GUI helpers and the entities they reference
  values <prefix>                         Stored state of entities, e.g. input_number.dhw_
  entry-options <title>                   Print a config-entry helper's stored settings
  build-map <before_dir> <after_dir>      Build an old->new entity ID map from two snapshots
  apply-map <map> [--apply] <path ...>    Replace old IDs with new ones (dry run unless --apply)
  helper-yaml                             Print YAML for GUI input_boolean / input_number helpers
EOF
}

need() {
  [[ -f "$1" ]] || { echo "missing file: $1" >&2; exit 1; }
}

cmd_snapshot() {
  local label="${1:?label, e.g. before}"
  local dest="$CFG/backups/snap-$label-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$dest"
  local f
  for f in "$ST"/core.entity_registry "$ST"/core.device_registry \
           "$ST"/core.config_entries "$ST"/core.restore_state \
           "$ST"/input_number "$ST"/input_boolean "$ST"/lovelace*; do
    if [[ -f "$f" ]]; then cp -p "$f" "$dest/"; fi
  done
  echo "$dest"
}

cmd_names() {
  local ent="${1:?entity_id}"
  need "$ST/core.entity_registry"; need "$ST/core.device_registry"
  jq -r --arg e "$ent" --slurpfile dev "$ST/core.device_registry" '
    (.data.entities[] | select(.entity_id == $e) | .device_id) as $d
    | $dev[0].data.devices[] | select(.id == $d)
    | "device: \(.name_by_user // .name)   area_id: \(.area_id // "none")"
  ' "$ST/core.entity_registry"
  echo "entity_id<TAB>name override<TAB>original name"
  jq -r --arg e "$ent" '
    (.data.entities[] | select(.entity_id == $e) | .device_id) as $d
    | .data.entities[] | select(.device_id == $d)
    | [.entity_id, (.name // "-"), (.original_name // "-")] | @tsv
  ' "$ST/core.entity_registry" | sort
}

cmd_refs() {
  local pat="${1:?regex pattern}"; shift || true
  local paths=("$@")
  [[ ${#paths[@]} -eq 0 ]] && paths=("$CFG")
  local ex=(--exclude-dir=.git --exclude-dir=backups --exclude-dir=deps
            --exclude='*.db*' --exclude='*.log*'
            --exclude=core.entity_registry --exclude=core.device_registry
            --exclude=core.restore_state --exclude=core.config_entries)
  echo "== Files (match count) =="
  grep -rIEc "${ex[@]}" -- "$pat" "${paths[@]}" | grep -v ':0$' || echo none
  echo
  echo "== Lines =="
  grep -rInE "${ex[@]}" -- "$pat" "${paths[@]}" || echo none
  echo
  echo "== Registered entities matching =="
  if [[ -f "$ST/core.entity_registry" ]]; then
    jq -r --arg p "$pat" '
      .data.entities[] | select(.entity_id | test($p))
      | "\(.entity_id)\t\(.platform)"
    ' "$ST/core.entity_registry" | sort
  fi
}

cmd_helpers() {
  local pat="${1:-samsung_ashp|m5atom_dev|heating_ashp|old_heating}"
  local f
  for f in core.config_entries core.entity_registry core.device_registry; do
    need "$ST/$f"
  done

  echo "== Storage helpers (type, id, name) =="
  local k
  for k in input_boolean input_button input_datetime input_number \
           input_select input_text counter timer schedule; do
    [[ -f "$ST/$k" ]] || continue
    jq -r --arg k "$k" '.data.items[]? | [$k, .id, (.name // "-")] | @tsv' "$ST/$k"
  done

  echo
  echo "== Config-entry helpers (domain, title, matching refs / attached device) =="
  jq -r --arg pat "$pat" \
    --slurpfile reg "$ST/core.entity_registry" \
    --slurpfile dev "$ST/core.device_registry" '
    ($reg[0].data.entities | map({key: .id, value: .entity_id}) | from_entries) as $eid
    | ($dev[0].data.devices | map({key: .id, value: (.name_by_user // .name // "")}) | from_entries) as $dname
    | def tokens:
        if type != "string" then empty
        elif test("^[0-9a-f]{32}$") then
          (if $eid[.] then $eid[.]
           elif $dname[.] then "device:" + $dname[.]
           else empty end)
        else scan("[a-z_]+\\.[a-z0-9_]+") end;
      ["template","statistics","derivative","integration","utility_meter",
       "threshold","min_max","group","trend","history_stats","filter","tod",
       "switch_as_x","generic_thermostat","generic_hygrostat","random",
       "bayesian","compensation","mold_indicator"] as $helpers
    | .data.entries[]
    | select(.source == "user" and (.domain | IN($helpers[])))
    | ([.options, .data] | [.. | tokens]
       | map(select(test($pat) or startswith("device:"))) | unique) as $hits
    | [.domain, .title, (if ($hits | length) > 0 then ($hits | join(",")) else "-" end)]
    | @tsv
  ' "$ST/core.config_entries" | sort
}

cmd_values() {
  local pre="${1:?entity prefix, e.g. input_number.dhw_}"
  need "$ST/core.restore_state"
  jq -r --arg p "$pre" '
    .data[] | select(.state.entity_id | startswith($p))
    | [.state.entity_id, .state.state] | @tsv
  ' "$ST/core.restore_state"
}

cmd_entry_options() {
  local t="${1:?config entry title}"
  need "$ST/core.config_entries"
  jq --arg t "$t" '
    .data.entries[] | select(.title == $t) | {domain, title, options}
  ' "$ST/core.config_entries"
}

cmd_build_map() {
  local b="${1:?before snapshot dir}" a="${2:?after snapshot dir}"
  need "$b/core.entity_registry"; need "$a/core.entity_registry"
  join -t $'\t' \
    <(jq -r '.data.entities[] | [.id, .entity_id] | @tsv' "$b/core.entity_registry" | sort) \
    <(jq -r '.data.entities[] | [.id, .entity_id] | @tsv' "$a/core.entity_registry" | sort) \
    | awk -F'\t' '$2 != $3 {print $2 "\t" $3}' | sort
}

cmd_apply_map() {
  local map="${1:?map file}"; shift
  local apply=0
  if [[ "${1:-}" == "--apply" ]]; then apply=1; shift; fi
  [[ $# -gt 0 ]] || { echo "give at least one path" >&2; return 1; }
  [[ -s "$map" ]] || { echo "map file is empty" >&2; return 1; }

  # Passing the .storage folder itself is skipped on purpose.
  # Name the dashboard files explicitly to edit them (HA stopped).
  local files
  files=$(grep -rIl --exclude-dir=.git --exclude-dir=backups --exclude-dir=.storage \
            -F -f <(cut -f1 "$map") -- "$@" || true)
  [[ -n "$files" ]] || { echo "no references found"; return 0; }

  local f
  if (( ! apply )); then
    echo "Dry run. Files and match counts:"
    while IFS= read -r f; do
      echo "  $f: $(grep -oF -f <(cut -f1 "$map") "$f" | wc -l)"
    done <<< "$files"
    echo "Re-run with --apply to edit."
    return 0
  fi

  # Longest old IDs first, so a short ID never matches inside a longer one.
  local sorted old new
  sorted=$(awk -F'\t' '{print length($1) "\t" $0}' "$map" | sort -rn | cut -f2-)
  while IFS=$'\t' read -r old new; do
    while IFS= read -r f; do
      OLD="$old" NEW="$new" perl -pi -e \
        'BEGIN{$o=quotemeta($ENV{OLD})} s/(?<![\w.])$o(?!\w)/$ENV{NEW}/g' "$f"
    done <<< "$files"
  done <<< "$sorted"
  echo "Done. Review the changes with git diff."
}

cmd_helper_yaml() {
  if [[ -f "$ST/input_boolean" ]]; then
    echo "input_boolean:"
    jq -r '.data.items[] | "  \(.id):\n    name: \(.name | @json)"
      + (if .icon then "\n    icon: \(.icon)" else "" end)' "$ST/input_boolean"
    echo
  fi
  if [[ -f "$ST/input_number" ]]; then
    echo "input_number:"
    jq -r '.data.items[] | "  \(.id):\n    name: \(.name | @json)\n    min: \(.min)\n    max: \(.max)\n    step: \(.step)\n    mode: \(.mode // "slider")"
      + (if .unit_of_measurement then "\n    unit_of_measurement: \(.unit_of_measurement | @json)" else "" end)
      + (if .icon then "\n    icon: \(.icon)" else "" end)' "$ST/input_number"
  fi
}

cmd="${1:-}"; shift || true
case "$cmd" in
  snapshot)      cmd_snapshot "$@" ;;
  names)         cmd_names "$@" ;;
  refs)          cmd_refs "$@" ;;
  helpers)       cmd_helpers "$@" ;;
  values)        cmd_values "$@" ;;
  entry-options) cmd_entry_options "$@" ;;
  build-map)     cmd_build_map "$@" ;;
  apply-map)     cmd_apply_map "$@" ;;
  helper-yaml)   cmd_helper_yaml ;;
  *)             usage; exit 1 ;;
esac
