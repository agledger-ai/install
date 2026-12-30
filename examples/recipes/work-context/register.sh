#!/usr/bin/env bash
# Agent Work Context: AGLedger horizontal recipe.
# Registers the work-context-v1 contract type against YOUR AGLedger Server.
#
# work-context-v1 is one of the example types the Server seeds into each new
# Org, with the same schema as types/. This script registers it only for an Org
# that does not have it (created by a release that did not seed it, on an
# install with AGLEDGER_SEED_EXAMPLE_SCHEMAS=false, or deleted since) and leaves
# an existing one untouched.
#
# Usage:
#   AGLEDGER_API_URL=... AGLEDGER_API_KEY=... ./register.sh
#
# AGLEDGER_API_KEY is an admin key with schemas:write. The work is done by
# ../register-types.sh, which documents the behavior, RECIPE_PUBLISHER and
# RECIPE_FORCE; copy it along with this directory.
#
# RECIPE_FORCE=1 (DESTRUCTIVE): disable + delete each type before POSTing, so
# the recipe's exact schema lands as a fresh v1. The engine refuses the delete
# if the type has live records. Use only to reset a test org.
HERE="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)"
SHARED="$HERE/../register-types.sh"
if [ ! -f "$SHARED" ]; then
  echo "register.sh needs register-types.sh in the directory above this recipe ($(dirname "$HERE")), and it is not there." >&2
  echo "Copy it from the recipes directory of the install kit beside this folder, then run this again." >&2
  exit 2
fi
exec bash "$SHARED" "$HERE" --keep-existing
