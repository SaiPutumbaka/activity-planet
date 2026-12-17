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
  privacy: "privacy 2026-12.2",
} as const;

/** What accept_legal_terms and legal_acceptances accept for each version (migration 77). */
export const LEGAL_VERSION_FORMAT = {
  terms: /^terms [0-9]{4}-[0-9]{2}\.[0-9]{1,3}$/,
  privacy: /^privacy [0-9]{4}-[0-9]{2}\.[0-9]{1,3}$/,
} as const;

/**
 * The Impressum's details (German DDG section 5: the provider's name, an address where documents
 * can be served, and a quick electronic contact), shared so the site's /impressum page and footer
 * and the app's You tab agree on whether it is published. Activity Planet is run by one person,
 * not a company, so the provider is that person; the email is the one on the Terms, Privacy and
 * Help pages.
 *
 * The name and the address are placeholders on purpose: they are the owner's own, and the owner
 * decides when they are published. TODO(owner): fill in the full name as it may be shown, and the
 * street address for service, one line per address line (for example "Example Street 1\n10115
 * Berlin\nGermany"). A business address service keeps the owner's home off the page; a P.O. box is
 * usually not enough in German practice. While either is empty, /impressum is a 404 in production,
 * no footer, sitemap or app link points to it and the Privacy Policy names no person, so an
 * incomplete notice is never published and neither detail appears without the other.
 */
export interface ImpressumDetails {
  name: string;
  address: string;
  email: string;
}

export const IMPRESSUM: ImpressumDetails = {
  name: "",
  address: "",
  email: "support@activityplanet.app",
};

/** Whether the Impressum has everything section 5 asks for, so it may be shown and linked. */
export function impressumReady(of: ImpressumDetails = IMPRESSUM): boolean {
  return of.name.trim() !== "" && of.address.trim() !== "";
}
