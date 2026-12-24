#!/usr/bin/env bash
# Links a project and puts its collector secret into the job's environment for the later steps:
#
#   bash .github/scripts/collector-secret.sh <project ref> <variable name>
#
# SUPABASE_ACCESS_TOKEN and SUPABASE_DB_PASSWORD are the project's own. The secret is never
# printed, and ::add-mask:: hides it if anything ever prints it. The link and the read are tried
# three times: on Dec 24, 2026 one lost answer ended a production run that said "not found" of a
# secret that was there.
set -euo pipefail

ref=$1
name=$2
said=$(mktemp)
trap 'rm -f "$said"' EXIT
query="select 'CSECRET:' || ds.decrypted_secret as v from vault.decrypted_secrets ds where ds.name = 'collector_secret'"

for n in 1 2 3; do
  if supabase link --project-ref "$ref" > /dev/null 2> "$said" &&
    out=$(supabase db query --linked "$query" 2> "$said"); then
    secret=$(grep -o 'CSECRET:[0-9a-f]\{64\}' <<< "$out" | head -n 1 | cut -d: -f2 || true)
    unset out
    if [ -n "$secret" ]; then
      echo "::add-mask::$secret"
      echo "$name=$secret" >> "$GITHUB_ENV"
      echo "Collector secret read (masked)."
      exit 0
    fi
    why="the vault answered without a collector_secret (is it there, and may this token read it?)"
  else
    # The CLI's own words, without its note about a newer version.
    why="Supabase refused or did not answer: $(grep -v 'new version of Supabase CLI\|recommend updating' "$said" | tail -n 1 | cut -c1-200 || true)"
  fi
  echo "Attempt $n of 3: $why"
  if [ "$n" -lt 3 ]; then sleep $((n * 15)); fi
done
echo "::error::No collector secret after 3 attempts: $why"
exit 1
