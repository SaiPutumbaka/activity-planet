import { queryOptions } from "@tanstack/react-query";

import { supabase } from "./supabase";

/**
 * Organizer sign-ups from the site's /organizers page (migration 83), for the admin panel's
 * Organizers tab: the open list (new, contacted) or the closed one (onboarded, declined), and the
 * status change with a private note.
 *
 *   useQuery(organizerSignupsQuery(true))
 *   await updateOrganizerSignup(id, "contacted", "Emailed Dec 22")
 */

export const SIGNUP_STATUSES = ["new", "contacted", "onboarded", "declined"] as const;
export type SignupStatus = (typeof SIGNUP_STATUSES)[number];

export const SIGNUP_STATUS_LABELS: Record<SignupStatus, string> = {
  new: "New",
  contacted: "Contacted",
  onboarded: "Set up",
  declined: "Not a fit",
};

export interface OrganizerSignupItem {
  id: string;
  reference: string;
  status: SignupStatus;
  receivedAt: string;
  name: string;
  email: string;
  groupName: string;
  activity: string;
  city: string;
  schedule: string;
  link: string | null;
  message: string;
  note: string;
  handledAt: string | null;
}

export const organizerSignupKeys = {
  all: ["admin", "organizer-signups"] as const,
  list: (open: boolean) => ["admin", "organizer-signups", open ? "open" : "closed"] as const,
};

function str(v: unknown): string {
  return typeof v === "string" ? v : "";
}

/** One row of mod_organizer_signups, with safe defaults for anything missing. */
export function decodeSignup(raw: unknown): OrganizerSignupItem | null {
  if (!raw || typeof raw !== "object") return null;
  const o = raw as Record<string, unknown>;
  const id = str(o.id);
  if (!id) return null;
  const status = (SIGNUP_STATUSES as readonly string[]).includes(str(o.status))
    ? (o.status as SignupStatus)
    : "new";
  const link = str(o.link);
  return {
    id,
    reference: str(o.reference),
    status,
    receivedAt: str(o.received_at),
    name: str(o.name),
    email: str(o.email),
    groupName: str(o.group_name),
    activity: str(o.activity),
    city: str(o.city),
    schedule: str(o.schedule),
    link: /^https:\/\//i.test(link) ? link : null,
    message: str(o.message),
    note: str(o.note),
    handledAt: str(o.handled_at) || null,
  };
}

export function decodeSignups(raw: unknown): OrganizerSignupItem[] {
  return Array.isArray(raw)
    ? raw.map(decodeSignup).filter((x): x is OrganizerSignupItem => x !== null)
    : [];
}

export const organizerSignupsQuery = (open: boolean) =>
  queryOptions({
    queryKey: organizerSignupKeys.list(open),
    queryFn: async (): Promise<OrganizerSignupItem[]> => {
      const { data, error } = await supabase.rpc("mod_organizer_signups", {
        p_open: open,
        p_limit: 200,
      });
      if (error) throw error;
      return decodeSignups(data);
    },
    staleTime: 15_000,
  });

export async function updateOrganizerSignup(
  id: string,
  status: SignupStatus,
  note?: string,
): Promise<void> {
  const { error } = await supabase.rpc("mod_organizer_signup_update", {
    p_id: id,
    p_status: status,
    ...(note !== undefined ? { p_note: note.trim() } : {}),
  });
  if (error) throw error;
}

const MESSAGES: Record<string, string> = {
  not_authenticated: "Your session ended. Sign in again.",
  forbidden: "This is for moderators.",
  invalid_status: "That status doesn't apply here.",
  not_found: "That sign-up is no longer on the list.",
};

/** A sentence for any error the two functions raise. */
export function signupErrorMessage(err: unknown): string {
  const message =
    typeof err === "object" &&
    err !== null &&
    typeof (err as { message?: unknown }).message === "string"
      ? (err as { message: string }).message.trim()
      : String(err ?? "");
  const known = MESSAGES[message];
  if (known) return known;
  if (/Failed to fetch|NetworkError|Load failed/i.test(message))
    return "Check your connection and try again.";
  return "Something went wrong. Try again.";
}

/** A ready-made first reply, so following up takes one tap from the card. */
export function followUpMailto(item: Pick<OrganizerSignupItem, "email" | "name" | "groupName">) {
  const first = item.name.split(/\s+/)[0] ?? "";
  const subject = `${item.groupName} on Activity Planet`;
  const body = `Hi ${first},\n\nThanks for signing up ${item.groupName} on Activity Planet!\n\n`;
  return `mailto:${encodeURIComponent(item.email)}?subject=${encodeURIComponent(subject)}&body=${encodeURIComponent(body)}`;
}
