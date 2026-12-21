import { toast } from "sonner";

import { SITE_URL } from "@/lib/site";

/** The site's public share page for a plan: works logged out, with an OG image and calendar links. */
export function eventShareUrl(id: string): string {
  return `${SITE_URL}/e/${id}`;
}

/**
 * The invite link (D-046): the site's /join page, which sends a newcomer to sign-up. The same
 * link for everyone: no member id, code or tracking parameter, so nothing about who shared it or
 * who opened it is recorded anywhere.
 */
export function inviteUrl(): string {
  return `${SITE_URL}/join`;
}

/** The invite's message: the member's own public handle, so friends can find them once they join. */
export function inviteText(handle: string | null | undefined): string {
  const h = (handle ?? "").trim().replace(/^@+/, "");
  return /^[a-z0-9_]{3,24}$/i.test(h)
    ? `Join me on Activity Planet, I'm @${h} there. Pick what you're into and see places and plans near you.`
    : "Join me on Activity Planet. Pick what you're into and see places and plans near you.";
}

/** Opens the share sheet (or copies) with the invite link and message. */
export function shareInvite(handle: string | null | undefined): Promise<void> {
  return shareLink({ url: inviteUrl(), title: "Activity Planet", text: inviteText(handle) });
}

/**
 * The native share sheet where there is one (iPhone, Android, installed web app), else the link
 * copied to the clipboard. Closing the sheet is not an error and says nothing.
 */
export async function shareLink({
  url,
  title,
  text,
}: {
  url: string;
  title?: string;
  /** A message for the share sheet; when copying, it goes in front of the link. */
  text?: string;
}): Promise<void> {
  if (typeof navigator.share === "function") {
    const data: ShareData = { url, ...(title ? { title } : {}), ...(text ? { text } : {}) };
    if (!navigator.canShare || navigator.canShare(data)) {
      try {
        await navigator.share(data);
        return;
      } catch (err) {
        if (err instanceof DOMException && err.name === "AbortError") return;
        // NotAllowedError (no user gesture left) and friends: fall through to copying.
      }
    }
  }
  try {
    await navigator.clipboard.writeText(text ? `${text} ${url}` : url);
    toast.success(text ? "Invite copied. Paste it in a message." : "Link copied.");
  } catch {
    toast.error(`Couldn't copy. The link is ${url}`);
  }
}
