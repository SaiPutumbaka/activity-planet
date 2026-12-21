import { describe, expect, it } from "vitest";

import {
  normalizeOrganizerLink,
  organizerSignupErrorCode,
  organizerSignupErrorMessage,
  organizerSignupRpcArgs,
  parseOrganizerSignup,
} from "../organizer-signup";

const base = {
  name: " Sam Organizer ",
  email: " Sam@Example.org ",
  group: "Grant Park Run Club",
  activity: "Social 5K run",
  city: "Atlanta",
  schedule: "Tuesdays 7 PM",
  link: "",
  message: "",
};

describe("normalizeOrganizerLink", () => {
  it("adds https to bare domains and upgrades http", () => {
    expect(normalizeOrganizerLink("instagram.com/grantparkrun")).toBe(
      "https://instagram.com/grantparkrun",
    );
    expect(normalizeOrganizerLink("http://club.example.org/x")).toBe("https://club.example.org/x");
    expect(normalizeOrganizerLink("https://meetup.com/a")).toBe("https://meetup.com/a");
  });
  it("leaves empty as null and handles as they are", () => {
    expect(normalizeOrganizerLink("  ")).toBeNull();
    expect(normalizeOrganizerLink("@grantparkrun")).toBe("@grantparkrun");
  });
});

describe("parseOrganizerSignup", () => {
  it("trims, lowercases the email and keeps optional fields", () => {
    const r = parseOrganizerSignup(base);
    expect(r).toEqual({
      ok: true,
      value: {
        name: "Sam Organizer",
        email: "sam@example.org",
        group: "Grant Park Run Club",
        activity: "Social 5K run",
        city: "Atlanta",
        schedule: "Tuesdays 7 PM",
        link: null,
        message: "",
      },
    });
  });

  it("names the first missing field", () => {
    expect(parseOrganizerSignup({ ...base, name: "S" })).toEqual({
      ok: false,
      error: "name_required",
    });
    expect(parseOrganizerSignup({ ...base, email: "nope" })).toEqual({
      ok: false,
      error: "invalid_email",
    });
    expect(parseOrganizerSignup({ ...base, group: "" })).toEqual({
      ok: false,
      error: "group_required",
    });
    expect(parseOrganizerSignup({ ...base, activity: " " })).toEqual({
      ok: false,
      error: "activity_required",
    });
    expect(parseOrganizerSignup({ ...base, city: "" })).toEqual({
      ok: false,
      error: "city_required",
    });
  });

  it("refuses long fields and bad links", () => {
    expect(parseOrganizerSignup({ ...base, message: "x".repeat(2001) })).toEqual({
      ok: false,
      error: "too_long",
    });
    expect(parseOrganizerSignup({ ...base, schedule: "x".repeat(201) })).toEqual({
      ok: false,
      error: "too_long",
    });
    expect(parseOrganizerSignup({ ...base, link: "@grantparkrun" })).toEqual({
      ok: false,
      error: "invalid_url",
    });
    expect(parseOrganizerSignup({ ...base, link: "https://a b.org" })).toEqual({
      ok: false,
      error: "invalid_url",
    });
  });

  it("accepts a pasted link without https", () => {
    const r = parseOrganizerSignup({ ...base, link: "instagram.com/grantparkrun" });
    expect(r.ok && r.value.link).toBe("https://instagram.com/grantparkrun");
  });

  it("refuses non-objects and survives wrong types", () => {
    expect(parseOrganizerSignup(null)).toEqual({ ok: false, error: "bad_request" });
    expect(parseOrganizerSignup({ ...base, city: 42 })).toEqual({
      ok: false,
      error: "city_required",
    });
  });
});

describe("organizerSignupRpcArgs", () => {
  it("maps to the database arguments", () => {
    const r = parseOrganizerSignup({ ...base, link: "meetup.com/x", message: "Hi" });
    if (!r.ok) throw new Error("expected ok");
    expect(organizerSignupRpcArgs(r.value)).toEqual({
      p_name: "Sam Organizer",
      p_email: "sam@example.org",
      p_group: "Grant Park Run Club",
      p_activity: "Social 5K run",
      p_city: "Atlanta",
      p_schedule: "Tuesdays 7 PM",
      p_link: "https://meetup.com/x",
      p_message: "Hi",
    });
  });
});

describe("organizer sign-up errors", () => {
  it("maps database messages to codes and codes to sentences", () => {
    expect(organizerSignupErrorCode("rate_limited")).toBe("rate_limited");
    expect(organizerSignupErrorCode("city_required")).toBe("city_required");
    expect(organizerSignupErrorCode("something else")).toBe("unavailable");
    expect(organizerSignupErrorMessage("nope")).toBe(organizerSignupErrorMessage("unavailable"));
    expect(organizerSignupErrorMessage("group_required")).toMatch(/group/);
  });
});
