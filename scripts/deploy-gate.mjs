// Keeps a release off the live site and app until its database change is in.
//
// Vercel runs this before every build of either project ("ignoreCommand" in apps/web/vercel.json
// and apps/app/vercel.json, from that folder). Exit code 0 skips the build, 1 goes on with it.
//
// A push to main starts two things at once: migrate.yml, which changes the database, and Vercel,
// which is faster and used to put the new version live first. So a production build is skipped while
// the database it will talk to is older than the newest migration in the commit. Once the database
// is ready, migrate.yml calls the deploy hooks and those builds pass. When a migration fails, no
// hook is called and the version that is live stays live. On GitHub a skipped build shows as
// "Canceled by Ignored Build Step", with a green mark: the release is live only once a later
// "Deployment has completed" follows it.
//
// Only a database known to be older skips a build. When its version cannot be read the build goes
// on, as does every error in here (Node ends with 1): a fix for an outage must be able to go live.
//
// The version is public.meta.schema_version, which anyone may read and every migration raises
// (deploy-gate.test.mjs holds new ones to that). Only versions and HTTP codes are printed.

import { readdirSync, readFileSync } from "node:fs";
import { setTimeout as sleep } from "node:timers/promises";

const SKIP = 0;
const BUILD = 1;
const TRIES = 3;

/** Compares the numbers, not the text: 2.9 is older than 2.83. */
function isOlder(a, b) {
  const [aMajor, aMinor] = a.split(".").map(Number);
  const [bMajor, bMinor] = b.split(".").map(Number);
  return aMajor < bMajor || (aMajor === bMajor && aMinor < bMinor);
}

/** The highest version a migration in this commit writes. */
function versionNeeded() {
  const folder = new URL("../supabase/migrations/", import.meta.url);
  let highest = "0.0";
  for (const name of readdirSync(folder).filter((file) => file.endsWith(".sql"))) {
    const sql = readFileSync(new URL(name, folder), "utf8").replace(/--[^\n]*/g, "");
    for (const [, version] of sql.matchAll(/'schema_version'\s*,\s*'(\d+\.\d+)'/g)) {
      if (isOlder(highest, version)) highest = version;
    }
  }
  return highest;
}

/** The version of the database this build will talk to, or why it could not be read. */
async function versionLive() {
  const address = process.env.VITE_SUPABASE_URL ?? process.env.NEXT_PUBLIC_SUPABASE_URL;
  const key =
    process.env.VITE_SUPABASE_PUBLISHABLE_KEY ?? process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY;
  if (!address || !key) return { problem: "no database address or key in the environment" };
  let problem;
  for (let attempt = 1; attempt <= TRIES; attempt++) {
    if (attempt > 1) await sleep(3_000);
    try {
      const response = await fetch(
        new URL("/rest/v1/meta?select=value&key=eq.schema_version", address),
        { headers: { apikey: key }, signal: AbortSignal.timeout(10_000) },
      );
      const version = response.ok ? (await response.json())?.[0]?.value : undefined;
      if (/^\d+\.\d+$/.test(version)) return { version };
      problem = `HTTP ${response.status}, no version`;
    } catch (error) {
      problem = error.name; // not the message, which can hold the address
    }
  }
  return { problem };
}

async function decide() {
  if (process.env.VERCEL_ENV !== "production") {
    console.log("Building: this is not a production build.");
    return BUILD;
  }
  const needed = versionNeeded();
  const live = await versionLive();
  if (!live.version) {
    console.log(`Building: the database version could not be read (${live.problem}).`);
    return BUILD;
  }
  if (isOlder(live.version, needed)) {
    console.log(
      `Skipping this build: the database is at ${live.version} and this commit needs ${needed}. ` +
        "migrate.yml starts the build once the database is ready.",
    );
    return SKIP;
  }
  console.log(
    `Building: the database is at ${live.version}, ready for this commit, which needs ${needed}.`,
  );
  return BUILD;
}

process.exit(await decide());
