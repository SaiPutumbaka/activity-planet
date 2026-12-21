/**
 * The organizer sign-up on the site's /organizers page (migration 83, submit_organizer_signup).
 * The same rules the database applies, mirrored so the form can say what is wrong before it
 * sends, plus plain-language messages for every error code the database or the site's
 * /api/organizer-signup route can return.
 *
 *   parseOrganizerSignup({...}) -> { ok: true, value } | { ok: false, error: "city_required" }
 *   organizerSignupRpcArgs(value) -> the submit_organizer_signup arguments
 */
import { z } from "zod";

export const ORGANIZER_SIGNUP_LIMITS = {
  name: 200,
  email: 254,
  group: 200,
  activity: 200,
  city: 200,
  schedule: 200,
  link: 2000,
  message: 2000,
} as const;

export type OrganizerSignupError =
  | "name_required"
  | "invalid_email"
  | "group_required"
  | "activity_required"
  | "city_required"
  | "too_long"
  | "invalid_url"
  | "rate_limited"
  | "verification_failed"
  | "bad_request"
  | "unavailable";

export interface OrganizerSignup {
  name: string;
  email: string;
  group: string;
  activity: string;
  city: string;
  schedule: string;
  link: string | null;
  message: string;
}

const EMAIL = /^[^@\s]+@[^@\s]+\.[^@\s]+$/;

const raw = z.object({
  name: z.string().catch(""),
  email: z.string().catch(""),
  group: z.string().catch(""),
  activity: z.string().catch(""),
  city: z.string().catch(""),
  schedule: z.string().catch(""),
  link: z.string().catch(""),
  message: z.string().catch(""),
});

/**
 * A link as people paste it: "instagram.com/club" or "www.club.org" gain https://, an
 * "@handle" or a bare word stays as it is and fails (they can put a handle in the message).
 */
export function normalizeOrganizerLink(input: string): string | null {
  const t = input.trim();
  if (t === "") return null;
  if (/^https:\/\//i.test(t)) return t;
  if (/^http:\/\//i.test(t)) return `https://${t.slice(7)}`;
  if (/^[a-z0-9-]+(\.[a-z0-9-]+)+(\/\S*)?$/i.test(t)) return `https://${t}`;
  return t;
}

export function parseOrganizerSignup(
  input: unknown,
): { ok: true; value: OrganizerSignup } | { ok: false; error: OrganizerSignupError } {
  if (!input || typeof input !== "object") return { ok: false, error: "bad_request" };
  const r = raw.parse(input);
  const L = ORGANIZER_SIGNUP_LIMITS;
  const name = r.name.trim();
  const email = r.email.trim().toLowerCase();
  const group = r.group.trim();
  const activity = r.activity.trim();
  const city = r.city.trim();
  const schedule = r.schedule.trim();
  const message = r.message.trim();
  const link = normalizeOrganizerLink(r.link);

  if (name.length < 2) return { ok: false, error: "name_required" };
  if (email.length > L.email || !EMAIL.test(email)) return { ok: false, error: "invalid_email" };
  if (group.length < 2) return { ok: false, error: "group_required" };
  if (activity.length < 2) return { ok: false, error: "activity_required" };
  if (city.length < 2) return { ok: false, error: "city_required" };
  if (
    name.length > L.name ||
    group.length > L.group ||
    activity.length > L.activity ||
    city.length > L.city ||
    schedule.length > L.schedule ||
    message.length > L.message
  ) {
    return { ok: false, error: "too_long" };
  }
  if (link !== null) {
    if (link.length > L.link) return { ok: false, error: "too_long" };
    if (!/^https:\/\/[^\s]+$/i.test(link) || /[\p{Cc}]/u.test(link)) {
      return { ok: false, error: "invalid_url" };
    }
  }
  return { ok: true, value: { name, email, group, activity, city, schedule, link, message } };
}

/** The submit_organizer_signup arguments for a parsed sign-up (p_client_hash is the route's). */
export function organizerSignupRpcArgs(v: OrganizerSignup) {
  return {
    p_name: v.name,
    p_email: v.email,
    p_group: v.group,
    p_activity: v.activity,
    p_city: v.city,
    p_schedule: v.schedule,
    p_link: v.link as string,
    p_message: v.message,
  };
}

const MESSAGES: Record<OrganizerSignupError, string> = {
  name_required: "Enter your name.",
  invalid_email: "Enter an email address we can reach you at.",
  group_required: "Enter your group's name.",
  activity_required: "Say what your group does, for example a Tuesday run or a board game night.",
  city_required: "Enter the city or neighborhood where you meet.",
  too_long: "One of the fields is too long. Please shorten it.",
  invalid_url:
    "Paste the full link, starting with https://. For an Instagram handle, put it in the message instead.",
  rate_limited:
    "We have already received a few sign-ups from you today. We'll be in touch about those; you can also email us.",
  verification_failed:
    "We could not confirm the form was sent by a person. Reload the page and try again, or email us.",
  bad_request: "Something in the form did not come through. Please try again.",
  unavailable: "We could not send your sign-up just now. Please try again, or email us.",
};

/** Plain-language message for an error code; unknown codes read as unavailable. */
export function organizerSignupErrorMessage(code: string): string {
  return MESSAGES[code as OrganizerSignupError] ?? MESSAGES.unavailable;
}

/** Maps a database error message (the exception text) to a known code. */
export function organizerSignupErrorCode(message: string | null | undefined): OrganizerSignupError {
  const m = (message ?? "").trim();
  return m in MESSAGES && m !== "unavailable" ? (m as OrganizerSignupError) : "unavailable";
}
