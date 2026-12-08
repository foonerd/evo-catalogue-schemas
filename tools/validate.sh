#!/usr/bin/env bash
# Validate a single shelf-schema TOML file.
#
# Usage:
#   ./tools/validate.sh schemas/org.evoframework/<rack>/<shelf>.v<N>.toml
#
# Requires `evo-plugin-tool` (from an evo-core release that has the
# `catalogue validate-shelf-schema` subcommand) on PATH, or the path
# passed via $EVO_PLUGIN_TOOL environment variable.

set -euo pipefail

if [[ $# -ne 1 ]]; then
    echo "usage: $0 <path-to-schema.toml>" >&2
    exit 2
fi

schema_path="$1"

if [[ ! -f "$schema_path" ]]; then
    echo "error: schema file not found: $schema_path" >&2
    exit 1
fi

evo_plugin_tool="${EVO_PLUGIN_TOOL:-evo-plugin-tool}"

if ! command -v "$evo_plugin_tool" >/dev/null 2>&1; then
    echo "error: $evo_plugin_tool not found on PATH" >&2
    echo "       set EVO_PLUGIN_TOOL or install evo-core's evo-plugin-tool" >&2
    exit 127
fi

# The tool checks a schemas tree, not a single file: it takes
# `catalogue validate-shelf-schema --schemas-path <dir>` and walks
# `<dir>/<rack>/<shelf>.v<N>.toml`. So the named file is copied into
# a directory of its own, under its rack directory name, and the tool
# is pointed at that directory. Only the named file is checked, and
# the directory is removed on every exit, including a failing check.
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT

rack="$(basename "$(dirname "$(realpath "$schema_path")")")"
mkdir -p "$stage/$rack"
cp "$schema_path" "$stage/$rack/"

"$evo_plugin_tool" catalogue validate-shelf-schema --schemas-path "$stage"
