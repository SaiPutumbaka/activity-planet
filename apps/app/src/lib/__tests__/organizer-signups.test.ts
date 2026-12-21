import { describe, expect, it, vi } from "vitest";

vi.mock("../supabase", () => ({ supabase: {} }));

import {
  decodeSignup,
  decodeSignups,
  followUpMailto,
  signupErrorMessage,
} from "../organizer-signups";

const row = {
  id: "0b9f2c1e-8d1a-4c33-9f0e-1a2b3c4d5e6f",
  reference: "OS-1A2B3C4D",
  status: "contacted",
  received_at: "2026-12-21T10:00:00Z",
  name: "Sam Organizer",
  email: "sam@example.org",
  group_name: "Grant Park Run Club",
  activity: "Social 5K run",
  city: "Atlanta",
  schedule: "Tuesdays 7 PM",
  link: "https://instagram.com/grantparkrun",
  message: "",
  note: "Emailed",
  handled_at: "2026-12-22T10:00:00Z",
};

describe("organizer sign-ups", () => {
  it("decodes a row", () => {
    expect(decodeSignup(row)).toMatchObject({
      reference: "OS-1A2B3C4D",
      status: "contacted",
      groupName: "Grant Park Run Club",
      link: "https://instagram.com/grantparkrun",
      handledAt: "2026-12-22T10:00:00Z",
    });
  });

  it("drops rows without an id and defaults odd values", () => {
    expect(decodeSignups([row, { reference: "x" }, null])).toHaveLength(1);
    const odd = decodeSignup({
      ...row,
      status: "weird",
      link: "javascript:alert(1)",
      handled_at: null,
    });
    expect(odd?.status).toBe("new");
    expect(odd?.link).toBeNull();
    expect(odd?.handledAt).toBeNull();
    expect(decodeSignups("nope")).toEqual([]);
  });

  it("builds a follow-up email", () => {
    const url = followUpMailto({
      email: "sam@example.org",
      name: "Sam Organizer",
      groupName: "GPRC",
    });
    expect(url.startsWith("mailto:sam%40example.org?subject=GPRC%20on%20Activity%20Planet")).toBe(
      true,
    );
    expect(decodeURIComponent(url)).toContain("Hi Sam,");
  });

  it("explains errors", () => {
    expect(signupErrorMessage({ message: "forbidden" })).toBe("This is for moderators.");
    expect(signupErrorMessage(new Error("Failed to fetch"))).toMatch(/connection/);
    expect(signupErrorMessage("??")).toMatch(/went wrong/);
  });
});
