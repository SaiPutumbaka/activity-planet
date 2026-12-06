/**
 * Where the public site (apps/web) and the product app (apps/app) are served: the production
 * domains (attached Nov 8). Each app reads its own env var (VITE_SITE_URL, NEXT_PUBLIC_SITE_URL,
 * NEXT_PUBLIC_APP_URL) and falls back to these through resolveUrl, so the fallback lives here
 * once. The vercel.app hosts sit behind Vercel Authentication, so they must never be a default:
 * a Terms, share or calendar link built from one would answer 401 to members.
 */
export const DEFAULT_SITE_URL = "https://activityplanet.app";
export const DEFAULT_APP_URL = "https://app.activityplanet.app";

/** The first non-empty candidate without its trailing slash, else the fallback. */
export function resolveUrl(fallback: string, ...candidates: (string | null | undefined)[]): string {
  const found = candidates.find((c) => typeof c === "string" && c.trim() !== "");
  return (found ?? fallback).trim().replace(/\/+$/, "");
}

/**
 * The published versions of the Terms of Service and the Privacy Policy (apps/web /terms and
 * /privacy show them). Bump one when its text changes; the app records the versions a member
 * accepted (accept_legal_terms, migration 77) when they finish onboarding. The database only
 * takes the form "terms YYYY-MM.N" and "privacy YYYY-MM.N" (LEGAL_VERSION_FORMAT below, the same
 * pattern as the check in migration 77): a version without the ".N" would be refused and no
 * acceptance would be recorded.
 */
export const LEGAL_VERSIONS = {
  terms: "terms 2026-11.2",
  privacy: "privacy 2026-12.1",
} as const;

/** What accept_legal_terms and legal_acceptances accept for each version (migration 77). */
export const LEGAL_VERSION_FORMAT = {
  terms: /^terms [0-9]{4}-[0-9]{2}\.[0-9]{1,3}$/,
  privacy: /^privacy [0-9]{4}-[0-9]{2}\.[0-9]{1,3}$/,
} as const;
