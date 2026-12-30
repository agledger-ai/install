#!/usr/bin/env bash
# Pharma GxP (complaint investigation and batch record release): AGLedger vertical recipe.
# Registers all contract types in this recipe against YOUR AGLedger Server.
#
# A recipe is a starting point you adapt, not a turnkey product. Stand it up,
# then keep / edit / rename / delete the types to fit how your shop actually runs.
#
# Usage:
#   AGLEDGER_API_URL=... AGLEDGER_API_KEY=... ./register.sh
#
# AGLEDGER_API_KEY is an admin key with schemas:write. The work is done by
# ../register-types.sh, which documents the behavior, RECIPE_PUBLISHER and
# RECIPE_FORCE; copy it along with this directory.
#
# RECIPE_FORCE=1 (DESTRUCTIVE): disable + delete each type before POSTing. Use
# only to reset a scratch org, never against an org with real data.
HERE="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)"
SHARED="$HERE/../register-types.sh"
if [ ! -f "$SHARED" ]; then
  echo "register.sh needs register-types.sh in the directory above this recipe ($(dirname "$HERE")), and it is not there." >&2
  echo "Copy it from the recipes directory of the install kit beside this folder, then run this again." >&2
  exit 2
fi
exec bash "$SHARED" "$HERE"
