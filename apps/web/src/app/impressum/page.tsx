import type { Metadata } from "next";
import Link from "next/link";
import { notFound } from "next/navigation";

import { IMPRESSUM, impressumReady, impressumVisible } from "@/lib/impressum";

export const metadata: Metadata = {
  title: "Impressum (legal notice)",
  description:
    "Who provides Activity Planet and how to reach them (Impressum under section 5 DDG).",
};

const link = "font-semibold text-text underline-offset-2 hover:underline";

function Section({ de, en, children }: { de: string; en: string; children: React.ReactNode }) {
  return (
    <section className="flex flex-col gap-3">
      <h2 className="flex flex-col gap-1 text-2xl font-semibold tracking-tight">
        <span lang="de">{de}</span>
        <span className="text-base font-medium text-text-2">{en}</span>
      </h2>
      <div className="flex flex-col gap-2 text-text-2">{children}</div>
    </section>
  );
}

/**
 * Impressum (EU findings, condition 9; German DDG section 5). Static. The details live in
 * packages/core/src/config/site.ts (IMPRESSUM): until the name and the address are filled, this
 * route is a 404 in production and the footer, sitemap and app leave it out, so an incomplete
 * notice is never published.
 *
 * Not on the page on purpose: a VAT ID (there is none), a register entry (no company), and the
 * consumer-arbitration statement of section 36 VSBG, which only binds traders with more than
 * ten employees. TODO(owner): once an EU representative (GDPR Article 27) or DSA Article 13
 * legal representative is appointed, name them here and in the Privacy Policy.
 */
export default function ImpressumPage() {
  if (!impressumVisible()) notFound();
  const ready = impressumReady();
  const lines = IMPRESSUM.address.split("\n").filter((l) => l.trim() !== "");

  return (
    <main className="mx-auto flex min-h-dvh max-w-2xl flex-col gap-10 px-4 py-16">
      {ready ? null : (
        <p
          role="note"
          className="rounded-card border border-border bg-surface-2 px-4 py-3 text-sm font-semibold text-text"
        >
          Preview only: the name and the postal address are not both filled in yet, so this page is
          not published.
        </p>
      )}

      <header className="flex flex-col gap-4">
        <p className="text-sm font-medium uppercase tracking-wide text-text-2">Activity Planet</p>
        <h1 className="flex flex-col gap-2 text-4xl font-semibold tracking-tight sm:text-5xl">
          <span lang="de">Impressum</span>
          <span className="text-2xl font-medium text-text-2">Legal notice</span>
        </h1>
        <p className="text-lg text-text-2">
          Activity Planet (the app and activityplanet.app) is provided by one person, not a company.
        </p>
      </header>

      <Section de="Angaben gemäß § 5 DDG" en="Information under section 5 of the German DDG">
        <address className="flex flex-col not-italic text-text">
          {IMPRESSUM.name.trim() ? (
            <span className="font-semibold">{IMPRESSUM.name}</span>
          ) : (
            <span className="text-text-2">[name to come]</span>
          )}
          {lines.length > 0 ? (
            lines.map((l) => <span key={l}>{l}</span>)
          ) : (
            <span className="text-text-2">[postal address to come]</span>
          )}
        </address>
      </Section>

      <Section de="Kontakt" en="Contact">
        <p>
          <span lang="de">E-Mail</span> / Email:{" "}
          <a href={`mailto:${IMPRESSUM.email}`} className={link}>
            {IMPRESSUM.email}
          </a>
        </p>
        <p>
          <span lang="de">Eine Person liest jede Nachricht.</span> A person reads every message.
          Answers to common questions are on the{" "}
          <Link href="/support" className={link}>
            Help and contact
          </Link>{" "}
          page.
        </p>
      </Section>

      <Section de="Weitere Informationen" en="More information">
        <ul className="list-disc space-y-2 pl-5">
          <li>
            <Link href="/privacy" className={link}>
              Privacy Policy
            </Link>{" "}
            (<span lang="de">Datenschutzerklärung</span>)
          </li>
          <li>
            <Link href="/terms" className={link}>
              Terms of Service
            </Link>{" "}
            (<span lang="de">Nutzungsbedingungen</span>)
          </li>
          <li>
            <Link href="/bot/remove" className={link}>
              Have an event listing removed
            </Link>
          </li>
        </ul>
      </Section>
    </main>
  );
}
