import { useState } from "react";
import { Link, createFileRoute, getRouteApi } from "@tanstack/react-router";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { CircleAlert, ExternalLink, Inbox, Mail, ShieldX } from "lucide-react";
import { toast } from "sonner";

import { AdminTabs } from "@/components/admin/admin-tabs";
import { ListSkeleton } from "@/components/hubs/hub-states";
import { TopBar } from "@/components/shell/top-bar";
import { Button } from "@/components/ui/button";
import { buttonVariants } from "@/components/ui/button-variants";
import { EmptyState } from "@/components/ui/empty-state";
import { SegmentedControl } from "@/components/ui/segmented";
import { FieldTextArea } from "@/components/ui/textarea";
import { isModeratorQuery } from "@/lib/chapters";
import { formatRelativeDay } from "@/lib/datetime";
import {
  SIGNUP_STATUSES,
  SIGNUP_STATUS_LABELS,
  followUpMailto,
  organizerSignupKeys,
  organizerSignupsQuery,
  signupErrorMessage,
  updateOrganizerSignup,
  type OrganizerSignupItem,
  type SignupStatus,
} from "@/lib/organizer-signups";

const appRoute = getRouteApi("/_app");

/**
 * Moderator list of organizer sign-ups from the site's /organizers page (migration 83). Each card
 * has the organizer's details, an Email button with a first line written, a private note, and the
 * status: new, contacted, set up (onboarded) or not a fit (declined).
 */
export const Route = createFileRoute("/_app/admin/organizers")({
  component: OrganizerSignupsPage,
});

function OrganizerSignupsPage() {
  const { session } = appRoute.useRouteContext();
  const isMod = useQuery(isModeratorQuery(session.user.id));
  return (
    <>
      <TopBar title="Moderation" back />
      <main className="flex flex-col gap-4 pt-2 pb-8 safe-px">
        <AdminTabs current="/admin/organizers" />
        {isMod.isPending ? (
          <ListSkeleton rows={3} rowClassName="h-28" />
        ) : isMod.isError ? (
          <EmptyState
            icon={CircleAlert}
            title="Couldn't check your access"
            body="Check your connection and try again."
            action={
              <Button variant="secondary" onClick={() => void isMod.refetch()}>
                Try again
              </Button>
            }
          />
        ) : !isMod.data ? (
          <EmptyState
            icon={ShieldX}
            title="Moderators only"
            body="This page is for the people who follow up with organizers."
            action={
              <Link to="/" className={buttonVariants({ variant: "secondary" })}>
                Go home
              </Link>
            }
          />
        ) : (
          <SignupList />
        )}
      </main>
    </>
  );
}

function SignupList() {
  const [view, setView] = useState<"open" | "closed">("open");
  const q = useQuery(organizerSignupsQuery(view === "open"));
  return (
    <div className="flex flex-col gap-4">
      <SegmentedControl
        label="Sign-ups"
        value={view}
        onChange={setView}
        options={[
          { value: "open", label: "To follow up" },
          { value: "closed", label: "Closed" },
        ]}
      />
      {q.isPending ? (
        <ListSkeleton rows={3} rowClassName="h-36" />
      ) : q.isError ? (
        <EmptyState
          icon={CircleAlert}
          title="Couldn't load sign-ups"
          body={signupErrorMessage(q.error)}
          action={
            <Button variant="secondary" onClick={() => void q.refetch()}>
              Try again
            </Button>
          }
        />
      ) : q.data.length === 0 ? (
        <EmptyState
          icon={Inbox}
          title={view === "open" ? "No one to follow up with" : "Nothing closed yet"}
          body="Organizers who sign up on the site's organizers page show up here."
        />
      ) : (
        <ul className="flex flex-col gap-3">
          {q.data.map((s) => (
            <li key={s.id}>
              <SignupCard item={s} />
            </li>
          ))}
        </ul>
      )}
    </div>
  );
}

function Detail({ label, value }: { label: string; value: string }) {
  if (!value) return null;
  return (
    <p className="text-[14px] text-text">
      <span className="text-text-2">{label}: </span>
      {value}
    </p>
  );
}

function SignupCard({ item }: { item: OrganizerSignupItem }) {
  const queryClient = useQueryClient();
  const [note, setNote] = useState(item.note);
  const update = useMutation({
    mutationFn: (status: SignupStatus) => updateOrganizerSignup(item.id, status, note),
    onSuccess: (_, status) => {
      void queryClient.invalidateQueries({ queryKey: organizerSignupKeys.all });
      toast.success(`Marked ${SIGNUP_STATUS_LABELS[status].toLowerCase()}.`);
    },
    onError: (err) => toast.error(signupErrorMessage(err)),
  });
  return (
    <article className="flex flex-col gap-3 rounded-card border border-border p-4">
      <header className="min-w-0">
        <p className="text-[13px] text-text-2">
          {SIGNUP_STATUS_LABELS[item.status]} · {item.city} · {formatRelativeDay(item.receivedAt)} ·{" "}
          <span className="font-mono">{item.reference}</span>
        </p>
        <h2 className="truncate text-[17px] font-bold">{item.groupName}</h2>
        <p className="text-[14px] text-text-2">{item.activity}</p>
      </header>
      <div className="flex flex-col gap-1">
        <Detail label="Contact" value={`${item.name} · ${item.email}`} />
        <Detail label="When" value={item.schedule} />
        <Detail label="Message" value={item.message} />
        {item.link ? (
          <a
            href={item.link}
            target="_blank"
            rel="noopener noreferrer nofollow"
            className="inline-flex max-w-full items-center gap-1 text-[14px] text-primary-text underline-offset-2 hover:underline"
          >
            <span className="truncate">{item.link}</span>
            <ExternalLink className="size-3.5 shrink-0" aria-hidden="true" />
          </a>
        ) : null}
      </div>
      <a
        href={followUpMailto(item)}
        className={buttonVariants({ variant: "secondary", className: "w-fit" })}
      >
        <Mail className="size-4" aria-hidden="true" />
        Email {item.name.split(/\s+/)[0]}
      </a>
      <FieldTextArea
        label="Private note (optional)"
        rows={2}
        maxLength={1000}
        value={note}
        onChange={(e) => setNote(e.target.value)}
      />
      <div className="grid grid-cols-2 gap-2">
        {SIGNUP_STATUSES.filter((s) => s !== item.status).map((s) => (
          <Button
            key={s}
            variant={s === "onboarded" ? "primary" : "secondary"}
            loading={update.isPending && update.variables === s}
            disabled={update.isPending}
            onClick={() => update.mutate(s)}
          >
            {s === "new" ? "Move back to new" : SIGNUP_STATUS_LABELS[s]}
          </Button>
        ))}
      </div>
    </article>
  );
}
