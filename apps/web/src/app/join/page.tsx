import type { Metadata } from "next";
import { Figtree } from "next/font/google";
import Link from "next/link";
import { Mark } from "@ap/ui/brand";

import { Footer, HowItWorks, Trust } from "@/components/landing/sections";
import { APP_URL } from "@/lib/site";

/**
 * The invite page (D-046): where a member's "Invite friends" link lands. Word of mouth is how
 * Activity Planet grows city by city, so this page says what it is and sends the visitor straight
 * to sign-up. It is the same page for everyone: it reads no query string, names no member, and
 * records nothing about the visitor (no referral codes, no tracking). It uses no request data, so
 * it is built once as a static page. It sets no openGraph object, so the site's root Open Graph
 * image (app/opengraph-image.tsx) stays the link preview.
 */

const figtree = Figtree({ subsets: ["latin"], display: "swap" });

export const metadata: Metadata = {
  title: { absolute: "You're invited to Activity Planet" },
  description:
    "A friend invited you to Activity Planet: hubs for what you're into, places to play near you and plans with real people, wherever you live. For adults 18 and over.",
  alternates: { canonical: "/join" },
};

/** Sign-up in the app (apps/app /auth/sign-up); the app sends a signed-in member to Home. */
const SIGN_UP_URL = `${APP_URL.replace(/\/+$/, "")}/auth/sign-up`;

export default function JoinPage() {
  return (
    <div className={`${figtree.className} min-h-dvh bg-surface text-text`}>
      <header className="mx-auto flex w-full max-w-5xl items-center justify-between px-4 py-4 sm:px-6">
        <Link href="/" className="inline-flex items-center gap-2" aria-label="Activity Planet home">
          <Mark size={28} />
          <span className="text-[17px] font-bold tracking-[-0.01em]">Activity Planet</span>
        </Link>
        <a
          href={APP_URL}
          className="inline-flex h-10 items-center rounded-control border border-border-strong px-4 text-[15px] font-semibold hover:bg-surface-2"
        >
          Sign in
        </a>
      </header>
      <main className="mx-auto flex w-full max-w-5xl flex-col gap-14 px-4 sm:px-6">
        <section aria-labelledby="join-title" className="flex flex-col gap-6 pt-6 sm:pt-10">
          <div className="flex flex-col gap-4">
            <h1
              id="join-title"
              className="text-[36px] leading-[1.08] font-extrabold tracking-[-0.03em] text-balance sm:text-[52px]"
            >
              A friend invited you to Activity Planet.
            </h1>
            <p className="max-w-2xl text-[18px] leading-relaxed text-text-2">
              Pick the things you&apos;re into, from climbing to board games, and see the places to
              do them near you, wherever you live. Post a plan, and the people nearby who share your
              hubs can join you.
            </p>
          </div>
          <div className="flex flex-wrap gap-3">
            <a
              href={SIGN_UP_URL}
              className="inline-flex h-12 items-center rounded-control bg-primary px-6 text-[16px] font-semibold text-on-primary hover:brightness-[1.03] focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-link"
            >
              Create your account
            </a>
            <Link
              href="/"
              className="inline-flex h-12 items-center rounded-control border border-border-strong bg-surface px-6 text-[16px] font-semibold text-text hover:bg-surface-2 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-link"
            >
              Learn more first
            </Link>
          </div>
          <p className="text-[14px] text-text-2">For adults 18 and over.</p>
        </section>
        <HowItWorks />
        <Trust />
        <Footer />
      </main>
    </div>
  );
}
