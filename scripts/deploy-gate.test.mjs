// node --test scripts/deploy-gate.test.mjs
//
// Runs the real command the way Vercel does and looks at its exit code (0 skips the build, 1 goes
// on), against a stand-in for the database's REST address on this machine.

import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { readdirSync, readFileSync } from "node:fs";
import { createServer } from "node:http";
import { describe, test } from "node:test";
import { fileURLToPath } from "node:url";

const SKIP = 0;
const BUILD = 1;

const folder = new URL("../supabase/migrations/", import.meta.url);
const migrations = readdirSync(folder)
  .filter((file) => file.endsWith(".sql"))
  .sort()
  .map((file) => {
    const sql = readFileSync(new URL(file, folder), "utf8").replace(/--[^\n]*/g, "");
    const written = [...sql.matchAll(/\('schema_version', '(\d+)\.(\d+)'\)/g)].at(-1);
    return { file, version: written && { major: +written[1], minor: +written[2] } };
  });
const { major, minor } = migrations.at(-1).version;
const newest = `${major}.${minor}`;

/** Runs the command; `answer` is what the database's address replies, or null for no database. */
async function gate(answer, env = {}) {
  let asked = 0;
  const server = createServer((request, response) => {
    asked += 1;
    assert.equal(request.url, "/rest/v1/meta?select=value&key=eq.schema_version");
    assert.equal(request.headers.apikey, "test-key");
    response.writeHead(answer.status ?? 200, { "content-type": "application/json" });
    response.end(answer.body ?? JSON.stringify([{ value: answer.version }]));
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const address = `http://127.0.0.1:${server.address().port}`;
  const child = spawn(
    process.execPath,
    [fileURLToPath(new URL("deploy-gate.mjs", import.meta.url))],
    {
      env: {
        VERCEL_ENV: "production",
        ...(answer && { VITE_SUPABASE_URL: address, VITE_SUPABASE_PUBLISHABLE_KEY: "test-key" }),
        ...(typeof env === "function" ? env(address) : env),
      },
    },
  );
  let output = "";
  child.stdout.on("data", (chunk) => (output += chunk));
  child.stderr.on("data", (chunk) => (output += chunk));
  const code = await new Promise((resolve) => child.on("close", resolve));
  server.close();
  return { code, output, asked };
}

describe("deploy gate", { concurrency: true }, () => {
  test("skips a production build while the database is one migration behind", async () => {
    const { code, output } = await gate({ version: `${major}.${minor - 1}` });
    assert.equal(code, SKIP, output);
    assert.match(
      output,
      new RegExp(`is at ${major}\\.${minor - 1} .* needs ${major}\\.${minor}\\.`),
    );
  });

  test("compares numbers, not text", async () => {
    assert.ok(minor > 9);
    assert.equal((await gate({ version: `${major}.9` })).code, SKIP);
    assert.equal((await gate({ version: `${major - 1}.${minor + 1}` })).code, SKIP);
  });

  test("builds when the database is ready or newer", async () => {
    for (const version of [newest, `${major}.${minor + 1}`, `${major + 1}.0`]) {
      const { code, output, asked } = await gate({ version });
      assert.equal(code, BUILD, output);
      assert.match(output, /ready for this commit/);
      assert.equal(asked, 1);
    }
  });

  test("reads the site's variable names too", async () => {
    const { code } = await gate({ version: `${major}.${minor - 1}` }, (address) => ({
      VITE_SUPABASE_URL: undefined,
      VITE_SUPABASE_PUBLISHABLE_KEY: undefined,
      NEXT_PUBLIC_SUPABASE_URL: `${address}/`,
      NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY: "test-key",
    }));
    assert.equal(code, SKIP);
  });

  test("never holds back a preview, and does not ask the database for one", async () => {
    const { code, asked } = await gate({ version: "1.0" }, { VERCEL_ENV: "preview" });
    assert.equal(code, BUILD);
    assert.equal(asked, 0);
  });

  test("builds when the version cannot be read, after three tries", async () => {
    const answers = [
      { status: 503, body: "down" },
      { status: 401, body: JSON.stringify([{ value: "1.0" }]) },
      { body: "[]" },
      { body: "not json" },
      { version: "soon" },
    ];
    await Promise.all(
      answers.map(async (answer) => {
        const { code, output, asked } = await gate(answer);
        assert.equal(code, BUILD, output);
        assert.match(output, /could not be read/);
        assert.equal(asked, 3);
      }),
    );
  });

  test("builds without a database address, and never prints one", async () => {
    assert.equal((await gate(null)).code, BUILD);
    const { code, output } = await gate(null, {
      VITE_SUPABASE_URL: "http://127.0.0.1:9",
      VITE_SUPABASE_PUBLISHABLE_KEY: "test-key",
    });
    assert.equal(code, BUILD);
    assert.doesNotMatch(output, /127\.0\.0\.1|test-key/);
  });
});

// The gate knows a migration by the version it writes, so one that forgets to raise it would let
// the app go live before its database change.
test("every migration raises schema_version", () => {
  // Fixes from the first week of the importer, applied long ago.
  const exceptions = new Set([
    "20261111000200_feed_v2_review_fixes.sql",
    "20261112000200_importer_campus_from_item.sql",
    "20261112000300_importer_review_fixes.sql",
    "20261112000400_importer_handoff_hash.sql",
  ]);
  let before = { file: "", version: { major: 0, minor: 0 } };
  for (const migration of migrations) {
    if (exceptions.has(migration.file)) continue;
    const { file, version } = migration;
    assert.ok(version, `${file} does not write a schema_version`);
    assert.ok(
      version.major > before.version.major ||
        (version.major === before.version.major && version.minor > before.version.minor),
      `${file} writes ${version.major}.${version.minor}, not higher than ${before.file}`,
    );
    before = migration;
  }
});
