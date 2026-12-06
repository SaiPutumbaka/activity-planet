import { useCallback, useEffect, useRef, useState, useSyncExternalStore } from "react";
import {
  infiniteQueryOptions,
  queryOptions,
  useQuery,
  useQueryClient,
  type InfiniteData,
  type QueryClient,
} from "@tanstack/react-query";
import {
  CHAT_POLL_MS,
  checkingRefreshDelay,
  MESSAGES_PAGE,
  TYPING_SEND_MS,
  TYPING_TTL_MS,
  checkingImageSeqs,
  createMessagingApi,
  mergeMessages,
  subscribeConversation,
  subscribeUserChats,
  typingLine,
  typingNames,
  type ChatListRow,
  type ChatMessage,
  type ChatTab,
  type ConversationSubscription,
  type PersonMet,
  type UnreadTotal,
} from "@ap/core/messaging";

import { supabase } from "./supabase";

/**
 * Messaging in the app (D-043, design section 14). The typed RPC calls, schemas, topics and the
 * outbox reducer are in @ap/core/messaging; this file holds the query options and the hooks.
 *
 *   useInfiniteQuery(chatListQuery(userId, "chats"))  // the Chats list (or "requests"), pages of 50
 *   useUnreadChats(userId)                            // { chats, requests } for the top-bar badge
 *   useInfiniteQuery(messagesQuery(conversationId))   // newest first, pages of 50 going back
 *   useConversationLive(conversationId, ...)          // conv:<id> signals, typing, poll fallback
 *   <ChatsRealtime userId />                          // one user:<uid>:chats channel, in the shell
 */

export const chat = createMessagingApi(supabase);

export const chatKeys = {
  all: ["chats"] as const,
  list: (userId: string, tab: ChatTab) => ["chats", "list", userId, tab] as const,
  unread: (userId: string) => ["chats", "unread", userId] as const,
  info: (conversationId: string) => ["chats", "info", conversationId] as const,
  messages: (conversationId: string) => ["chats", "messages", conversationId] as const,
  met: (userId: string) => ["chats", "met", userId] as const,
  search: (q: string) => ["chats", "search", q] as const,
};

/** Rows per page of the Chats list and People you've met. */
export const LIST_PAGE = 50;

type ListCursor = { at: string; id: string } | null;

/** Pages newest first; the cursor is the (activity_at, conversation_id) of the last row. */
export const chatListQuery = (userId: string, tab: ChatTab) =>
  infiniteQueryOptions({
    queryKey: chatKeys.list(userId, tab),
    queryFn: ({ pageParam }) =>
      chat.chatList(tab, pageParam?.at ?? null, LIST_PAGE, pageParam?.id ?? null),
    initialPageParam: null as ListCursor,
    getNextPageParam: (last: ChatListRow[]): ListCursor => {
      const row = last[last.length - 1];
      return last.length < LIST_PAGE || !row
        ? null
        : { at: row.activity_at, id: row.conversation_id };
    },
    staleTime: 10_000,
  });

export const unreadChatsQuery = (userId: string) =>
  queryOptions({
    queryKey: chatKeys.unread(userId),
    queryFn: (): Promise<UnreadTotal> => chat.unreadTotal(),
    staleTime: 15_000,
  });

export const conversationInfoQuery = (conversationId: string) =>
  queryOptions({
    queryKey: chatKeys.info(conversationId),
    queryFn: () => chat.info(conversationId),
    staleTime: 15_000,
    retry: (count, err) => count < 1 && !/not_found|forbidden/.test(String((err as Error).message)),
  });

/** Pages newest first; the cursor is the lowest seq of the last page. */
export const messagesQuery = (conversationId: string) =>
  infiniteQueryOptions({
    queryKey: chatKeys.messages(conversationId),
    queryFn: ({ pageParam }) =>
      chat.messages(conversationId, { before: pageParam, limit: MESSAGES_PAGE }),
    initialPageParam: null as number | null,
    getNextPageParam: (last: ChatMessage[]) =>
      last.length < MESSAGES_PAGE ? null : (last[last.length - 1]?.seq ?? null),
    staleTime: Infinity,
    // Signals keep the first page fresh; refetching every page on focus is not needed.
    refetchOnWindowFocus: false,
  });

/** The newest people you've met (the New message picker; search finds the rest). */
export const peopleYouMetQuery = (userId: string) =>
  queryOptions({
    queryKey: chatKeys.met(userId),
    queryFn: () => chat.peopleYouMet(null, LIST_PAGE),
    staleTime: 60_000,
  });

/** Every person you've met, a page at a time; the cursor is (last_plan.starts_at, user_id). */
export const peopleYouMetPagesQuery = (userId: string) =>
  infiniteQueryOptions({
    queryKey: [...chatKeys.met(userId), "pages"] as const,
    queryFn: ({ pageParam }) =>
      chat.peopleYouMet(pageParam?.at ?? null, LIST_PAGE, pageParam?.id ?? null),
    initialPageParam: null as ListCursor,
    getNextPageParam: (last: PersonMet[]): ListCursor => {
      const row = last[last.length - 1];
      const at = row?.last_plan?.starts_at;
      return last.length < LIST_PAGE || !row || !at ? null : { at, id: row.user_id };
    },
    staleTime: 60_000,
  });

export interface PersonResult {
  id: string;
  first_name: string;
  handle: string;
  avatar_url: string | null;
}

/** People by handle prefix (profiles RLS shows active adults; blocks hide both ways). */
export const personSearchQuery = (q: string, selfId: string) =>
  queryOptions({
    queryKey: chatKeys.search(q),
    queryFn: async (): Promise<PersonResult[]> => {
      const term = q.trim().replace(/^@/, "").toLowerCase();
      if (term.length < 2 || !/^[a-z0-9_.]+$/.test(term)) return [];
      const { data, error } = await supabase
        .from("profiles")
        .select("id,first_name,handle,avatar_url")
        .ilike("handle", `${term.replace(/_/g, "\\_")}%`)
        .neq("id", selfId)
        .eq("status", "active")
        .order("handle")
        .limit(10);
      if (error) throw error;
      return data;
    },
    staleTime: 30_000,
  });

/* ------------------------------------------------------------------ */
/* The user's chats channel                                            */
/* ------------------------------------------------------------------ */

let chatsLive = false;
const liveListeners = new Set<() => void>();
function setChatsLive(v: boolean) {
  if (chatsLive === v) return;
  chatsLive = v;
  for (const l of liveListeners) l();
}

/** Whether the user:<uid>:chats channel is subscribed now. */
export function useChatsLiveStatus(): boolean {
  return useSyncExternalStore(
    (cb) => {
      liveListeners.add(cb);
      return () => liveListeners.delete(cb);
    },
    () => chatsLive,
    () => false,
  );
}

function refreshChatLists(queryClient: QueryClient, userId: string) {
  void queryClient.invalidateQueries({ queryKey: ["chats", "list", userId] });
  void queryClient.invalidateQueries({ queryKey: chatKeys.unread(userId) });
}

/**
 * One user:<uid>:chats channel while signed in (mounted once in the app shell). A dm or group
 * signal refreshes the list and the badge; event, hub and chapter rooms have no personal signal
 * and refresh on the list's own poll and focus.
 */
export function ChatsRealtime({ userId }: { userId: string }) {
  const queryClient = useQueryClient();
  useEffect(() => {
    const sub = subscribeUserChats(supabase, userId, {
      onActivity: (s) => {
        refreshChatLists(queryClient, userId);
        void queryClient.invalidateQueries({ queryKey: chatKeys.info(s.conversation_id) });
      },
      onRequest: () => refreshChatLists(queryClient, userId),
      onStatus: (status) => setChatsLive(status === "SUBSCRIBED"),
    });
    return () => {
      setChatsLive(false);
      sub.unsubscribe();
    };
  }, [queryClient, userId]);
  return null;
}

/** The badge numbers, live over the chats channel and polled every 60 s and on focus. */
export function useUnreadChats(userId: string): UnreadTotal {
  const live = useChatsLiveStatus();
  const q = useQuery({
    ...unreadChatsQuery(userId),
    refetchInterval: live ? 60_000 : CHAT_POLL_MS,
    refetchIntervalInBackground: false,
  });
  return q.data ?? { chats: 0, requests: 0 };
}

/* ------------------------------------------------------------------ */
/* A conversation                                                       */
/* ------------------------------------------------------------------ */

type MessagePages = InfiniteData<ChatMessage[], number | null>;

/** Puts newer (or changed) messages into the first page of the cached history. */
export function mergeIntoPages(
  data: MessagePages | undefined,
  incoming: readonly ChatMessage[],
): MessagePages | undefined {
  if (!data || incoming.length === 0) return data;
  const byId = new Map(incoming.map((m) => [m.id, m]));
  const pages = data.pages.map((p) => p.map((m) => byId.get(m.id) ?? m));
  const known = new Set(pages.flat().map((m) => m.id));
  const fresh = incoming.filter((m) => !known.has(m.id));
  const [first = [], ...rest] = pages;
  return { ...data, pages: [mergeMessages(first, fresh), ...rest] };
}

/** Fetches what came after the newest message held (and refreshes updated rows). */
export async function fetchNewer(
  queryClient: QueryClient,
  conversationId: string,
  updated?: number | readonly number[],
): Promise<void> {
  const key = chatKeys.messages(conversationId);
  const data = queryClient.getQueryData<MessagePages>(key);
  if (!data) {
    await queryClient.invalidateQueries({ queryKey: key });
    return;
  }
  const newest = data.pages[0]?.[0]?.seq ?? 0;
  // The oldest row loaded while older history exists that is not (the last page is full): an
  // update to a row below it is left alone. Read back, that row would be merged into the newest
  // page, out of order and ahead of the paging cursor; it is read fresh when its page loads.
  const lastPage = data.pages[data.pages.length - 1] ?? [];
  const floor = lastPage.length >= MESSAGES_PAGE ? (lastPage[lastPage.length - 1]?.seq ?? 0) : 0;
  const tasks: Promise<ChatMessage[]>[] = [chat.messages(conversationId, { after: newest })];
  // Updates to messages already shown: read those rows again, in one range read when they sit
  // within a page of each other (the photo-label refresh asks for several at once).
  const shown = (updated == null ? [] : typeof updated === "number" ? [updated] : [...updated])
    .filter((s) => s <= newest && s >= floor)
    .sort((a, b) => a - b);
  if (shown.length > 0) {
    const lo = shown[0]!;
    const hi = shown[shown.length - 1]!;
    // Bounded on both sides: get_messages hides some rows from the viewer (another member's
    // photo that is still being checked, a blocked author), so a read with only an upper bound
    // and a count would run past lo into history that is not loaded and merge it out of order.
    const inSpan = (rows: ChatMessage[], from: number, to: number) =>
      rows.filter((m) => m.seq >= from && m.seq <= to);
    if (hi - lo + 1 <= MESSAGES_PAGE)
      tasks.push(
        chat
          .messages(conversationId, { before: hi + 1, after: lo - 1, limit: hi - lo + 1 })
          .then((rows) => inSpan(rows, lo, hi)),
      );
    else
      for (const s of shown)
        tasks.push(
          chat
            .messages(conversationId, { before: s + 1, after: s - 1, limit: 1 })
            .then((rows) => inSpan(rows, s, s)),
        );
  }
  const results = (await Promise.all(tasks)).flat();
  // An updated row the reader may no longer see (a block, a ban) is dropped from the cache.
  const got = new Set(results.map((m) => m.seq));
  const gone = new Set(shown.filter((s) => !got.has(s)));
  queryClient.setQueryData<MessagePages>(key, (old) => {
    const merged = mergeIntoPages(old, results);
    if (!merged || gone.size === 0) return merged;
    return { ...merged, pages: merged.pages.map((p) => p.filter((m) => !gone.has(m.seq))) };
  });
}

export interface ConversationLive {
  live: boolean;
  /** The typing line for the room, or null. */
  typing: string | null;
  /** Call on composer changes; sends at most every 3 seconds. */
  notifyTyping: () => void;
}

/**
 * The conv:<id> channel for an open conversation: a `msg` or `msg_update` signal fetches through
 * get_messages; typing (dm and group only) is shown for members the viewer can see. While the
 * channel is not subscribed the history is polled every 30 s.
 */
export function useConversationLive(
  conversationId: string,
  opts: {
    userId: string;
    typingEnabled: boolean;
    /** Member ids whose typing may be shown. */
    members: ReadonlySet<string>;
    names: ReadonlyMap<string, string>;
    canPost: boolean;
  },
): ConversationLive {
  const queryClient = useQueryClient();
  const [live, setLive] = useState(false);
  const [seen, setSeen] = useState<Map<string, { name: string; at: number }>>(new Map());
  const [now, setNow] = useState(() => Date.now());
  const subRef = useRef<ConversationSubscription | null>(null);
  const lastTypingRef = useRef(0);
  const { userId, typingEnabled, canPost } = opts;

  useEffect(() => {
    const sub = subscribeConversation(supabase, conversationId, {
      onMessage: () => {
        void fetchNewer(queryClient, conversationId);
        void queryClient.invalidateQueries({ queryKey: ["chats", "list", userId] });
        void queryClient.invalidateQueries({ queryKey: chatKeys.unread(userId) });
      },
      onUpdate: (s) => void fetchNewer(queryClient, conversationId, s.seq),
      onTyping: (s) => {
        setSeen((prev) => {
          const next = new Map(prev);
          next.set(s.user_id, { name: s.first_name ?? "Someone", at: Date.now() });
          return next;
        });
        setNow(Date.now());
      },
      onStatus: (status) => setLive(status === "SUBSCRIBED"),
    });
    subRef.current = sub;
    return () => {
      subRef.current = null;
      setLive(false);
      sub.unsubscribe();
    };
  }, [conversationId, queryClient, userId]);

  // Poll fallback while the channel is down.
  useEffect(() => {
    if (live) return;
    const t = window.setInterval(() => {
      if (document.visibilityState === "visible") void fetchNewer(queryClient, conversationId);
    }, CHAT_POLL_MS);
    return () => window.clearInterval(t);
  }, [conversationId, live, queryClient]);

  // Typing lines expire.
  useEffect(() => {
    if (seen.size === 0) return;
    const t = window.setTimeout(() => {
      const at = Date.now();
      setNow(at);
      setSeen((prev) => {
        const next = new Map([...prev].filter(([, v]) => at - v.at <= TYPING_TTL_MS));
        return next.size === prev.size ? prev : next;
      });
    }, 1000);
    return () => window.clearTimeout(t);
  }, [seen, now]);

  const notifyTyping = useCallback(() => {
    if (!typingEnabled || !canPost) return;
    const t = Date.now();
    if (t - lastTypingRef.current < TYPING_SEND_MS) return;
    lastTypingRef.current = t;
    subRef.current?.sendTyping();
  }, [canPost, typingEnabled]);

  // Names come from the member list, not from the payload (a forged name shows nothing new).
  const named = new Map(
    [...seen].map(([id, v]) => [id, { ...v, name: opts.names.get(id) ?? v.name }] as const),
  );
  const typing = typingEnabled ? typingLine(typingNames(named, opts.members, userId, now)) : null;
  return { live, typing, notifyTyping };
}

/**
 * Re-reads the viewer's own photos that are still being checked while the tab is visible, so
 * their "Photo is being checked" label clears once image-guard's verdict is stored even when the
 * msg_update signal was missed (the poll fallback reads only newer messages). The automatic check
 * answers within seconds, so the first reads come ten seconds apart; a photo that waits
 * for a moderator can wait for hours, so the reads then slow down (checkingRefreshDelay) instead
 * of asking every ten seconds all day. Starts over when the set of waiting photos changes, and
 * stops as soon as no photo of theirs is being checked.
 */
export function useRefreshCheckingImages(conversationId: string, messages: readonly ChatMessage[]) {
  const queryClient = useQueryClient();
  const seqs = checkingImageSeqs(messages).join(",");
  useEffect(() => {
    if (!seqs) return;
    const list = seqs.split(",").map(Number);
    let tick = 0;
    let t = 0;
    const run = () => {
      // One call a tick: the newer-messages read once, and the waiting photos in one range read.
      // A hidden tab reads nothing and does not move on to the slower steps.
      if (document.visibilityState === "visible") {
        void fetchNewer(queryClient, conversationId, list).catch(() => {});
        tick += 1;
      }
      t = window.setTimeout(run, checkingRefreshDelay(tick));
    };
    // Back on screen (a phone unlocked, a tab chosen again): read now and start over quickly,
    // since the signal for the verdict may have been missed while the tab was in the background.
    const onVisible = () => {
      if (document.visibilityState !== "visible") return;
      window.clearTimeout(t);
      tick = 0;
      run();
    };
    document.addEventListener("visibilitychange", onVisible);
    t = window.setTimeout(run, checkingRefreshDelay(0));
    return () => {
      window.clearTimeout(t);
      document.removeEventListener("visibilitychange", onVisible);
    };
  }, [conversationId, queryClient, seqs]);
}

/**
 * Marks the conversation read up to `seq` when the newest message is on screen and the tab is
 * visible, at most once a second, and never backwards.
 */
export function useMarkRead(
  conversationId: string,
  userId: string,
  seq: number,
  onScreen: boolean,
) {
  const queryClient = useQueryClient();
  const sentRef = useRef(0);
  useEffect(() => {
    if (!onScreen || seq <= sentRef.current) return;
    const t = window.setTimeout(() => {
      if (document.visibilityState !== "visible" || seq <= sentRef.current) return;
      sentRef.current = seq;
      void chat
        .markRead(conversationId, seq)
        .then(() => {
          void queryClient.invalidateQueries({ queryKey: chatKeys.unread(userId) });
          void queryClient.invalidateQueries({ queryKey: ["chats", "list", userId] });
        })
        .catch(() => {
          sentRef.current = 0;
        });
    }, 1000);
    return () => window.clearTimeout(t);
  }, [conversationId, onScreen, queryClient, seq, userId]);
}

/** A signed URL (1 hour) for a visible chat image, cached per path. */
export const chatImageUrlQuery = (path: string) =>
  queryOptions({
    queryKey: ["chats", "image", path] as const,
    queryFn: async (): Promise<string> => {
      const { data, error } = await supabase.storage
        .from("chat-images")
        .createSignedUrl(path, 3600);
      if (error) throw error;
      return data.signedUrl;
    },
    staleTime: 50 * 60 * 1000,
  });

/** Where a chat row's context links: the plan, hub or chapter. */
export function contextLink(
  row: Pick<ChatListRow, "kind" | "context">,
):
  | { to: "/events/$id"; params: { id: string } }
  | { to: "/hubs/$slug"; params: { slug: string } }
  | { to: "/chapters/$slug"; params: { slug: string } }
  | null {
  const c = row.context;
  if (!c) return null;
  if (row.kind === "event" && c.event_id) return { to: "/events/$id", params: { id: c.event_id } };
  if (row.kind === "hub" && c.slug) return { to: "/hubs/$slug", params: { slug: c.slug } };
  if (row.kind === "chapter" && c.slug) return { to: "/chapters/$slug", params: { slug: c.slug } };
  return null;
}
