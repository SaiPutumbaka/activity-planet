import { NextResponse } from "next/server";
import { createClient } from "@supabase/supabase-js";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

/** "2.76" as [2, 76]; null when the text is not major.minor. */
function parseVersion(v: string): [number, number] | null {
  const m = /^(\d+)\.(\d+)$/.exec(v.trim());
  return m ? [Number(m[1]), Number(m[2])] : null;
}

/**
 * True when the database's schema version is the expected one or newer. EXPECTED_SCHEMA_VERSION
 * is the oldest schema this deploy works with: a newer database is normal (every migration bumps
 * the version, and migrations go out with or before the code that needs them), so only an older
 * one fails. Versions that are not major.minor are compared as text, exactly.
 */
function schemaAtLeast(schema: string, expected: string): boolean {
  const s = parseVersion(schema);
  const e = parseVersion(expected);
  if (!s || !e) return schema === expected;
  return s[0] > e[0] || (s[0] === e[0] && s[1] >= e[1]);
}

/**
 * Liveness + schema probe. Reads the schema version each migration writes, so a database that
 * is down, or older than this deploy needs, fails here, loudly, instead of in a user's signup.
 * Also the target of the uptime check in keepalive.yml (every 15 minutes).
 */
export async function GET() {
  const url = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const key = process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY;
  if (!url || !key) {
    return NextResponse.json({ ok: false, error: "missing_env" }, { status: 500 });
  }

  const supabase = createClient(url, key, { auth: { persistSession: false } });
  // public.meta is readable by anon and carries the schema version written by each migration,
  // so a deploy that outruns its migration shows up here as a database older than expected.
  const { data, error } = await supabase
    .from("meta")
    .select("value")
    .eq("key", "schema_version")
    .maybeSingle();

  if (error) {
    return NextResponse.json(
      { ok: false, error: error.code ?? "db_error", message: error.message },
      { status: 503 },
    );
  }
  const schema = typeof data?.value === "string" ? data.value : null;
  const expected = (process.env.EXPECTED_SCHEMA_VERSION ?? "").trim() || null;
  const ok = schema !== null && (expected === null || schemaAtLeast(schema, expected));
  return NextResponse.json(
    { ok, schema, expected, checkedAt: new Date().toISOString() },
    { status: ok ? 200 : 503 },
  );
}
