"use client";

import Script from "next/script";
import { useState, type FormEvent, type InputHTMLAttributes } from "react";
import {
  ORGANIZER_SIGNUP_LIMITS,
  organizerSignupErrorMessage,
  parseOrganizerSignup,
} from "@ap/core/validation";

/** Cloudflare Turnstile: shown when the site key is configured; the route checks it. */
const TURNSTILE_SITE_KEY = process.env.NEXT_PUBLIC_TURNSTILE_SITE_KEY ?? "";

declare global {
  interface Window {
    turnstile?: { reset: (widget?: string) => void };
  }
}

const field =
  "w-full min-w-0 rounded-xl border border-border bg-surface px-4 py-3 text-base text-text placeholder:text-text-3 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary";

function TextField({
  id,
  label,
  help,
  max,
  required = false,
  ...rest
}: {
  id: string;
  label: string;
  help?: string;
  max: number;
  required?: boolean;
} & InputHTMLAttributes<HTMLInputElement>) {
  return (
    <div className="flex flex-col gap-2">
      <label htmlFor={id} className="font-semibold">
        {label}
        {required ? null : <span className="font-normal text-text-2"> (optional)</span>}
      </label>
      <input
        id={id}
        name={id}
        required={required}
        maxLength={max}
        className={field}
        aria-describedby={help ? `${id}-help` : undefined}
        {...rest}
      />
      {help ? (
        <p id={`${id}-help`} className="text-sm text-text-2">
          {help}
        </p>
      ) : null}
    </div>
  );
}

/**
 * The organizer sign-up form (modelled on the listing removal form): checked here for quick
 * feedback, then again by the route and the database.
 */
export function SignupForm({ supportEmail }: { supportEmail: string }) {
  const [error, setError] = useState<string | null>(null);
  const [sending, setSending] = useState(false);
  const [reference, setReference] = useState<string | null>(null);
  const L = ORGANIZER_SIGNUP_LIMITS;

  async function onSubmit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const f = new FormData(e.currentTarget);
    const input = {
      name: String(f.get("name") ?? ""),
      email: String(f.get("email") ?? ""),
      group: String(f.get("group") ?? ""),
      activity: String(f.get("activity") ?? ""),
      city: String(f.get("city") ?? ""),
      schedule: String(f.get("schedule") ?? ""),
      link: String(f.get("link") ?? ""),
      message: String(f.get("message") ?? ""),
    };
    const checked = parseOrganizerSignup(input);
    if (!checked.ok) {
      setError(organizerSignupErrorMessage(checked.error));
      return;
    }
    setError(null);
    setSending(true);
    try {
      const res = await fetch("/api/organizer-signup", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          ...input,
          turnstileToken: String(f.get("cf-turnstile-response") ?? ""),
        }),
      });
      const body = (await res.json().catch(() => ({}))) as { reference?: string; error?: string };
      if (!res.ok || !body.reference) {
        setError(organizerSignupErrorMessage(body.error ?? "unavailable"));
        window.turnstile?.reset();
        return;
      }
      setReference(body.reference);
    } catch {
      setError(organizerSignupErrorMessage("unavailable"));
    } finally {
      setSending(false);
    }
  }

  if (reference) {
    return (
      <div role="status" className="flex flex-col gap-3 rounded-2xl bg-going-tint p-6">
        <h3 className="text-2xl font-semibold tracking-tight">Thanks, we have it</h3>
        <p className="text-text-2">
          We&apos;ll email you about your group. Your reference is{" "}
          <strong className="font-mono text-text">{reference}</strong> if you write to us.
        </p>
      </div>
    );
  }

  return (
    <form onSubmit={onSubmit} noValidate className="flex flex-col gap-6">
      <TextField id="name" label="Your name" autoComplete="name" max={L.name} required />
      <TextField
        id="email"
        label="Email address we can reach you at"
        type="email"
        autoComplete="email"
        max={L.email}
        required
      />
      <TextField
        id="group"
        label="Your group's name"
        autoComplete="organization"
        max={L.group}
        required
      />
      <TextField
        id="activity"
        label="What does your group do?"
        placeholder="Social 5K run, pickup soccer, board games"
        max={L.activity}
        required
      />
      <TextField
        id="city"
        label="Where do you meet?"
        placeholder="City or neighborhood"
        autoComplete="address-level2"
        max={L.city}
        required
      />
      <TextField
        id="schedule"
        label="How often?"
        placeholder="Tuesdays at 7 PM, first Sunday of the month"
        max={L.schedule}
      />
      <TextField
        id="link"
        label="Link to your group"
        type="url"
        inputMode="url"
        autoComplete="url"
        placeholder="https://"
        help="Your website, Instagram, Meetup or calendar page."
        max={L.link}
      />
      <div className="flex flex-col gap-2">
        <label htmlFor="message" className="font-semibold">
          Anything else? <span className="font-normal text-text-2">(optional)</span>
        </label>
        <textarea
          id="message"
          name="message"
          rows={3}
          maxLength={L.message}
          placeholder="How many people usually come, your Instagram handle, questions for us"
          className={field}
        />
      </div>

      {TURNSTILE_SITE_KEY ? (
        <>
          <Script src="https://challenges.cloudflare.com/turnstile/v0/api.js" async defer />
          <div className="cf-turnstile" data-sitekey={TURNSTILE_SITE_KEY} />
        </>
      ) : null}

      {error ? (
        <p role="alert" className="rounded-xl bg-danger-tint p-4 text-text">
          {error}
        </p>
      ) : null}

      <div className="flex flex-col gap-3 sm:flex-row sm:items-center">
        <button
          type="submit"
          disabled={sending}
          className="inline-flex w-fit items-center rounded-full bg-primary px-6 py-3 text-base font-semibold text-on-primary disabled:opacity-60"
        >
          {sending ? "Sending..." : "Sign up my group"}
        </button>
        <p className="text-sm text-text-2">
          Trouble with the form? Email{" "}
          <a
            href={`mailto:${supportEmail}?subject=Organizer%20sign-up`}
            className="font-semibold break-all text-text underline-offset-2 hover:underline"
          >
            {supportEmail}
          </a>
          .
        </p>
      </div>
    </form>
  );
}
