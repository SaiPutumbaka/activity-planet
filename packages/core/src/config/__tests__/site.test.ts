import { describe, expect, it } from "vitest";

import {
  DEFAULT_APP_URL,
  DEFAULT_SITE_URL,
  IMPRESSUM,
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
  const email = "support@activityplanet.app";
  const address = "Example Street 1\n10115 Berlin\nGermany";

  it("reuses the support inbox", () => {
    expect(IMPRESSUM.email).toBe(email);
  });

  it("stays unpublished until the owner gives both the name and the postal address", () => {
    // Both ship empty: no page, footer, sitemap or app link, and no name in the Privacy Policy.
    expect(impressumReady()).toBe(IMPRESSUM.name.trim() !== "" && IMPRESSUM.address.trim() !== "");
    expect(impressumReady({ name: "", address: "", email })).toBe(false);
    expect(impressumReady({ name: "Erika Mustermann", address: "  \n ", email })).toBe(false);
    expect(impressumReady({ name: "  ", address, email })).toBe(false);
    expect(impressumReady({ name: "Erika Mustermann", address, email })).toBe(true);
  });
});
