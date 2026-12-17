import { describe, expect, it } from "vitest";

import {
  DEFAULT_APP_URL,
  DEFAULT_SITE_URL,
  IMPRESSUM,
  IMPRESSUM_ADDRESS,
  LEGAL_VERSIONS,
  LEGAL_VERSION_FORMAT,
  impressumReady,
} from "../site";

describe("legal versions", () => {
  it("have the form the database accepts, or no acceptance would be recorded", () => {
    expect(LEGAL_VERSIONS.terms).toMatch(LEGAL_VERSION_FORMAT.terms);
    expect(LEGAL_VERSIONS.privacy).toMatch(LEGAL_VERSION_FORMAT.privacy);
    // The month alone is not a version: accept_legal_terms raises invalid_version on it.
    expect("privacy 2026-12").not.toMatch(LEGAL_VERSION_FORMAT.privacy);
  });
});

describe("default addresses", () => {
  it("are the public production domains, never a vercel.app host", () => {
    expect(DEFAULT_SITE_URL).toBe("https://activityplanet.app");
    expect(DEFAULT_APP_URL).toBe("https://app.activityplanet.app");
  });
});

describe("Impressum", () => {
  it("names the provider and reuses the support inbox", () => {
    expect(IMPRESSUM.name).toBe("Saimounish Putumbaka");
    expect(IMPRESSUM.email).toBe("support@activityplanet.app");
  });

  it("stays unpublished until a postal address is filled in", () => {
    // The placeholder ships empty: no page, footer, sitemap or app link until the owner fills it.
    expect(impressumReady()).toBe(IMPRESSUM_ADDRESS.trim() !== "");
    expect(impressumReady("")).toBe(false);
    expect(impressumReady("   \n ")).toBe(false);
    expect(impressumReady("Example Street 1\n10115 Berlin\nGermany")).toBe(true);
  });
});
