import type { Metadata } from "next";
import Link from "next/link";

import { APP_URL } from "@/lib/site";
import { SignupForm } from "./signup-form";

// Placeholder until the mailbox exists (FOUNDER-TODO item 16); same address as /support.
const SUPPORT_EMAIL = "support@activityplanet.app";

export const metadata: Metadata = {
  title: "For organizers",
  description:
    "Run a run club, a pickup game, a board game night or another regular meetup? Put it on Activity Planet so people near you who are into it can find it and show up. Free for organizers.",
  alternates: { canonical: "/organizers" },
};

const GETS = [
  {
    title: "Found by the right people",
    body: "Your plans show up first for people near you who joined that hobby, above the public events we collect.",
  },
  {
    title: "Set it once, every week",
    body: "Post a weekly series and each week's plan appears on its own, with its own RSVP list.",
  },
  {
    title: "Know who's coming",
    body: "Going, interested and waitlist counts, a cap if you want one, and check-in at the door.",
  },
  {
    title: "A chat for every plan",
    body: "Everyone going can ask questions and sort out rides before they meet you.",
  },
  {
    title: "Keep your calendar",
    body: "Already post events on your own website or a calendar feed? Connect it and they list themselves.",
  },
  {
    title: "Free to use",
    body: "Listing your group and its plans costs nothing, and there are no ads.",
  },
] as const;

/**
 * Public, no sign-in: the organizer sign-up (migration 83). Explains what an organizer gets, then
 * the form, which posts to /api/organizer-signup; the founder follows up from the admin panel's
 * Organizers tab. Anyone who would rather start alone goes straight to the app.
 */
export default function OrganizersPage() {
  return (
    <main className="mx-auto flex min-h-dvh max-w-2xl flex-col gap-12 px-4 py-16">
      <header className="flex flex-col gap-4">
        <p className="text-sm font-medium tracking-wide text-text-2 uppercase">
          <Link href="/" className="underline-offset-2 hover:underline">
            Activity Planet
          </Link>{" "}
          for organizers
        </p>
        <h1 className="text-4xl font-semibold tracking-tight text-balance sm:text-5xl">
          Bring your group to Activity Planet
        </h1>
        <p className="text-lg text-text-2">
          Run a run club, a pickup game, a board game night, a language swap or any other regular
          meetup? Activity Planet helps people near you who are into it find it, say they&apos;re
          coming and show up. Tell us about your group and we&apos;ll help you set it up.
        </p>
        <div className="flex flex-wrap gap-3">
          <a
            href="#sign-up"
            className="inline-flex h-12 items-center rounded-full bg-primary px-6 text-base font-semibold text-on-primary hover:brightness-[1.03] focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary"
          >
            Sign up your group
          </a>
          <a
            href={APP_URL}
            className="inline-flex h-12 items-center rounded-full border border-border-strong px-6 text-base font-semibold text-text hover:bg-surface-2"
          >
            Start in the app
          </a>
        </div>
      </header>

      <section aria-labelledby="what-you-get" className="flex flex-col gap-5">
        <h2 id="what-you-get" className="text-2xl font-semibold tracking-tight">
          What you get
        </h2>
        <ul className="grid grid-cols-1 gap-4 sm:grid-cols-2">
          {GETS.map((g) => (
            <li key={g.title} className="flex flex-col gap-1 rounded-2xl bg-surface-2 p-4">
              <span className="font-semibold text-text">{g.title}</span>
              <span className="text-text-2">{g.body}</span>
            </li>
          ))}
        </ul>
      </section>

      <section
        id="sign-up"
        aria-labelledby="sign-up-title"
        className="flex scroll-mt-6 flex-col gap-4"
      >
        <h2 id="sign-up-title" className="text-2xl font-semibold tracking-tight">
          Sign up your group
        </h2>
        <p className="text-text-2">
          A few details are enough. You don&apos;t need an account yet; we&apos;ll email you to help
          set it up.
        </p>
        <SignupForm supportEmail={SUPPORT_EMAIL} />
      </section>

      <section aria-labelledby="next" className="flex flex-col gap-3">
        <h2 id="next" className="text-2xl font-semibold tracking-tight">
          What happens next
        </h2>
        <ol className="list-decimal space-y-2 pl-5 text-text-2">
          <li>We email you at the address you give, to say hello and answer any questions.</li>
          <li>
            You make a free account in the app and post your group&apos;s next plan, or its weekly
            series. We can walk you through it.
          </li>
          <li>People near you who picked your activity see it and tap Going.</li>
        </ol>
        <p className="text-text-2">
          Prefer to start on your own?{" "}
          <a href={APP_URL} className="font-semibold text-text underline-offset-2 hover:underline">
            Open the app
          </a>
          , sign up and post your first plan. Organizers who already publish a calendar can connect
          it from the Organizer page in the app.
        </p>
      </section>

      <p className="text-sm text-text-3">
        We use your name and email only to follow up about your group. We delete them a year after
        we close your sign-up, or two years after you send it, whichever comes first. See our{" "}
        <Link href="/privacy" className="underline underline-offset-2">
          Privacy Policy
        </Link>
        .
      </p>
    </main>
  );
}
