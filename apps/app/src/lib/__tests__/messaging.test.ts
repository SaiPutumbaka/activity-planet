import { describe, expect, it, vi } from "vitest";
import { QueryClient, type InfiniteData } from "@tanstack/react-query";
import type { ChatMessage } from "@ap/core/messaging";

vi.mock("../supabase", () => ({ supabase: { rpc: vi.fn() } }));

const { chat, chatKeys, contextLink, fetchNewer, mergeIntoPages, messagesQuery } =
  await import("../messaging");

const msg = (seq: number, body = `m${seq}`): ChatMessage => ({
  id: `id${seq}`,
  seq,
  author: null,
  kind: "text",
  body,
  image: null,
  created_at: "2026-11-05T10:00:00Z",
  deleted: null,
  hidden: false,
  mine: false,
  client_id: null,
});

const pages = (...p: ChatMessage[][]): InfiniteData<ChatMessage[], number | null> => ({
  pages: p,
  pageParams: p.map((_, i) => (i === 0 ? null : 0)),
});

describe("mergeIntoPages", () => {
  it("puts new messages on the first page, newest first", () => {
    const out = mergeIntoPages(pages([msg(3), msg(2)], [msg(1)]), [msg(5), msg(4)]);
    expect(out?.pages[0]?.map((m) => m.seq)).toEqual([5, 4, 3, 2]);
    expect(out?.pages[1]?.map((m) => m.seq)).toEqual([1]);
  });

  it("replaces an updated row where it is, without duplicating it", () => {
    const out = mergeIntoPages(pages([msg(3)], [msg(2), msg(1)]), [msg(2, "")]);
    expect(out?.pages[1]?.[0]?.body).toBe("");
    expect(out?.pages.flat()).toHaveLength(3);
  });

  it("leaves the cache alone with nothing new", () => {
    const data = pages([msg(1)]);
    expect(mergeIntoPages(data, [])).toBe(data);
    expect(mergeIntoPages(undefined, [msg(1)])).toBeUndefined();
  });
});

describe("fetchNewer", () => {
  // get_messages as the viewer sees it: `hidden` rows are left out (another member's photo that
  // is still being checked, a blocked author); newest first unless only `after` is given.
  function fakeServer(total: number, hidden: ReadonlySet<number>, changed: ReadonlySet<number>) {
    const calls: { before?: number | null; after?: number | null; limit?: number }[] = [];
    const spy = vi.spyOn(chat, "messages").mockImplementation((_id, opts = {}) => {
      calls.push(opts);
      let rows = Array.from({ length: total }, (_, i) => i + 1).filter(
        (seq) =>
          !hidden.has(seq) &&
          (opts.before == null || seq < opts.before) &&
          (opts.after == null || seq > opts.after),
      );
      const asc = opts.after != null && opts.before == null;
      rows = asc ? rows : rows.reverse();
      return Promise.resolve(
        rows
          .slice(0, opts.limit ?? 50)
          .map((seq) => msg(seq, changed.has(seq) ? "new" : `m${seq}`)),
      );
    });
    return { calls, spy };
  }
  const loaded = (from: number, to: number, hidden: ReadonlySet<number>) =>
    Array.from({ length: from - to + 1 }, (_, i) => from - i)
      .filter((seq) => !hidden.has(seq))
      .map((seq) => msg(seq));

  it("re-reads several rows in one read bounded on both sides, never pulling in older history", async () => {
    // 200 messages, 200 down to 98 loaded; 120 to 122 are hidden from this viewer.
    const hidden = new Set([120, 121, 122]);
    const { calls, spy } = fakeServer(200, hidden, new Set([99, 145]));
    const qc = new QueryClient();
    const key = chatKeys.messages("c1");
    qc.setQueryData(key, pages(loaded(200, 151, hidden), loaded(150, 98, hidden)));
    const before = qc
      .getQueryData<InfiniteData<ChatMessage[]>>(key)!
      .pages.flat()
      .map((m) => m.seq);

    await fetchNewer(qc, "c1", [145, 99]);

    const after = qc.getQueryData<InfiniteData<ChatMessage[]>>(key)!.pages.flat();
    // Same rows in the same order: nothing below 98 came in, nothing moved.
    expect(after.map((m) => m.seq)).toEqual(before);
    expect(after.find((m) => m.seq === 145)?.body).toBe("new");
    expect(after.find((m) => m.seq === 99)?.body).toBe("new");
    expect(calls).toContainEqual({ before: 146, after: 98, limit: 47 });
    spy.mockRestore();
  });

  it("reads rows more than a page apart one by one, and drops a row the viewer can no longer see", async () => {
    const hidden = new Set([40]);
    const { calls, spy } = fakeServer(200, hidden, new Set([190]));
    const qc = new QueryClient();
    const key = chatKeys.messages("c2");
    // 40 is still in the cache from before it was hidden.
    qc.setQueryData(key, pages(loaded(200, 151, new Set()), [msg(40)]));

    await fetchNewer(qc, "c2", [40, 190]);

    const after = qc.getQueryData<InfiniteData<ChatMessage[]>>(key)!.pages.flat();
    expect(after.some((m) => m.seq === 40)).toBe(false);
    expect(after.some((m) => m.seq === 39)).toBe(false);
    expect(after.find((m) => m.seq === 190)?.body).toBe("new");
    expect(calls).toContainEqual({ before: 41, after: 39, limit: 1 });
    expect(calls).toContainEqual({ before: 191, after: 189, limit: 1 });
    spy.mockRestore();
  });
});

describe("fetchNewer and history that is not loaded", () => {
  it("leaves an update below the loaded history alone when older pages exist", async () => {
    const calls: { before?: number | null; after?: number | null; limit?: number }[] = [];
    const spy = vi.spyOn(chat, "messages").mockImplementation((_id, opts = {}) => {
      calls.push(opts);
      // Only the row asked for by an exact two-sided read exists on this fake server.
      return Promise.resolve(opts.before === 121 && opts.after === 119 ? [msg(120, "new")] : []);
    });
    const qc = new QueryClient();
    const key = chatKeys.messages("c3");
    // One full page (200 down to 151): older history exists and is not loaded.
    const page = Array.from({ length: 50 }, (_, i) => msg(200 - i));
    qc.setQueryData(key, pages(page));

    await fetchNewer(qc, "c3", 120);

    const after = qc.getQueryData<InfiniteData<ChatMessage[]>>(key)!.pages.flat();
    expect(after.map((m) => m.seq)).toEqual(page.map((m) => m.seq));
    expect(calls).toEqual([{ after: 200 }]);
    spy.mockRestore();
  });

  it("still reads an update below a short last page (all history is loaded)", async () => {
    const spy = vi
      .spyOn(chat, "messages")
      .mockImplementation((_id, opts = {}) =>
        Promise.resolve(opts.before === 4 && opts.after === 2 ? [msg(3, "new")] : []),
      );
    const qc = new QueryClient();
    const key = chatKeys.messages("c4");
    qc.setQueryData(key, pages([msg(5), msg(4), msg(3), msg(2)]));
    await fetchNewer(qc, "c4", 3);
    const after = qc.getQueryData<InfiniteData<ChatMessage[]>>(key)!.pages.flat();
    expect(after.find((m) => m.seq === 3)?.body).toBe("new");
    spy.mockRestore();
  });
});

describe("messagesQuery", () => {
  it("pages back from the lowest seq of a full page, and stops on a short one", () => {
    const q = messagesQuery("c1");
    const full = Array.from({ length: 50 }, (_, i) => msg(100 - i));
    expect(q.getNextPageParam(full, [full], null, [null])).toBe(51);
    expect(q.getNextPageParam([msg(3)], [[msg(3)]], null, [null])).toBeNull();
  });
});

describe("contextLink", () => {
  it("links a room's chat row to its plan, hub or chapter", () => {
    expect(contextLink({ kind: "event", context: { event_id: "e1" } })).toEqual({
      to: "/events/$id",
      params: { id: "e1" },
    });
    expect(contextLink({ kind: "hub", context: { slug: "running" } })?.to).toBe("/hubs/$slug");
    expect(contextLink({ kind: "dm", context: null })).toBeNull();
  });
});
