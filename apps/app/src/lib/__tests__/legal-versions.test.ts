import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";
import { LEGAL_VERSIONS, LEGAL_VERSION_FORMAT } from "@ap/core/site";

// Onboarding sends LEGAL_VERSIONS to accept_legal_terms and carries on when the call fails, so a
// version the database refuses would silently record no acceptance for every new member.
describe("legal versions against the database", () => {
  const sql = readFileSync(
    fileURLToPath(
      new URL(
        "../../../../../supabase/migrations/20270109000100_launch_audit_ops.sql",
        import.meta.url,
      ),
    ),
    "utf8",
  );

  it("uses the same patterns as accept_legal_terms and legal_acceptances (migration 77)", () => {
    for (const kind of ["terms", "privacy"] as const) {
      const pattern = `'${LEGAL_VERSION_FORMAT[kind].source}'`;
      // Once as the table's check constraint and once in the function.
      expect(sql.split(pattern).length - 1, kind).toBeGreaterThanOrEqual(2);
    }
  });

  it("sends versions those patterns accept", () => {
    expect(LEGAL_VERSIONS.terms).toMatch(LEGAL_VERSION_FORMAT.terms);
    expect(LEGAL_VERSIONS.privacy).toMatch(LEGAL_VERSION_FORMAT.privacy);
  });
});
