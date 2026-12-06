import { describe, expect, it, vi } from "vitest";

import { createMessagingApi } from "../api";
import {
  CHAT_IMAGE_MAX_SIDE,
  canAttachImages,
  chatImagePath,
  CHECKING_REFRESH_MS,
  checkingImageSeqs,
  checkingRefreshDelay,
  fitWithin,
  imageLabel,
  imageLoadable,
} from "../images";

const uid = "6f1c1c1e-5b8e-4a3e-9d0a-3d1f2b4c5a6e";
const conv = "0b7c1a2e-3d4f-4a5b-8c6d-7e8f9a0b1c2d";
const img = "1f2e3d4c-5b6a-4978-8695-a4b3c2d1e0f9";

describe("chatImagePath", () => {
  it("builds the path send_message and the storage policy accept", () => {
    expect(chatImagePath(uid, conv, img)).toBe(`${uid}/${conv}/${img}.jpg`);
    expect(chatImagePath(uid.toUpperCase(), conv, img)).toBe(`${uid}/${conv}/${img}.jpg`);
  });
  it("refuses anything that is not three ids", () => {
    expect(() => chatImagePath(uid, "../x", img)).toThrow("image_invalid");
    expect(() => chatImagePath("", conv, img)).toThrow();
  });
});

describe("canAttachImages", () => {
  const base = { images_enabled: true, can_post: null, request: null } as const;
  it("is hidden while chat images are off", () => {
    expect(canAttachImages({ ...base, images_enabled: false })).toBe(false);
  });
  it("needs posting rights and no outgoing request", () => {
    expect(canAttachImages(base)).toBe(true);
    expect(canAttachImages({ ...base, can_post: "account_too_new" })).toBe(false);
    expect(canAttachImages({ ...base, request: "sent" })).toBe(false);
    expect(canAttachImages({ ...base, request: "received" })).toBe(true);
  });
});

describe("fitWithin", () => {
  it("scales the long side down and never enlarges", () => {
    expect(fitWithin(4000, 3000)).toEqual({ width: CHAT_IMAGE_MAX_SIDE, height: 1200 });
    expect(fitWithin(3000, 4000)).toEqual({ width: 1200, height: CHAT_IMAGE_MAX_SIDE });
    expect(fitWithin(800, 600)).toEqual({ width: 800, height: 600 });
    expect(fitWithin(0, 600)).toEqual({ width: 0, height: 0 });
  });
});

describe("image states", () => {
  const msg = (state: string | null, mine = false) => ({
    kind: "image" as const,
    image: { state, path: `${uid}/${conv}/${img}.jpg` },
    mine,
  });
  it("labels every state that is not shown", () => {
    expect(imageLabel(msg("visible"))).toBeNull();
    expect(imageLabel(msg("pending"))).toBe("Photo is being checked");
    expect(imageLabel(msg("classifying"))).toBe("Photo is being checked");
    expect(imageLabel(msg("queued"))).toBe("Photo is being checked");
    expect(imageLabel(msg("blocked"))).toBe("This photo can't be shared");
    expect(imageLabel(msg("removed"))).toBe("Photo removed");
    expect(imageLabel({ kind: "text", image: null })).toBeNull();
  });
  it("loads a photo when visible, or for its sender while it is checked", () => {
    expect(imageLoadable(msg("visible"))).toBe(true);
    expect(imageLoadable(msg("classifying"))).toBe(false);
    expect(imageLoadable(msg("classifying", true))).toBe(true);
    expect(imageLoadable(msg("blocked", true))).toBe(false);
    expect(
      imageLoadable({ kind: "image", image: { state: "visible", path: null }, mine: false }),
    ).toBe(false);
  });
});

describe("send with a photo", () => {
  it("passes p_image_path only when there is one", async () => {
    const rpc = vi.fn().mockResolvedValue({
      data: { id: img, seq: 3, created_at: "2026-11-06T10:00:00Z", duplicate: false },
      error: null,
    });
    const api = createMessagingApi({ rpc } as never);
    await api.send(conv, img, "", `${uid}/${conv}/${img}.jpg`);
    expect(rpc).toHaveBeenLastCalledWith("send_message", {
      p_conversation: conv,
      p_client_id: img,
      p_body: "",
      p_image_path: `${uid}/${conv}/${img}.jpg`,
    });
    await api.send(conv, img, "hi");
    expect(rpc).toHaveBeenLastCalledWith("send_message", {
      p_conversation: conv,
      p_client_id: img,
      p_body: "hi",
    });
  });
});

describe("checkingImageSeqs", () => {
  const m = (seq: number, state: string | null, mine = true, kind: "image" | "text" = "image") => ({
    seq,
    kind,
    mine,
    image: kind === "image" ? { state, path: null } : null,
  });
  it("lists only the viewer's own photos still being checked, oldest first", () => {
    expect(
      checkingImageSeqs([
        m(9, "pending"),
        m(3, "classifying"),
        m(5, "visible"),
        m(6, "queued", false),
        m(7, null, true, "text"),
        m(4, "queued"),
        m(8, "blocked"),
      ]),
    ).toEqual([3, 4, 9]);
  });
  it("is empty once every photo has a verdict, and capped", () => {
    expect(checkingImageSeqs([m(1, "visible"), m(2, "removed")])).toEqual([]);
    // The newest are kept, so a photo just sent is in the set while older ones still wait.
    expect(checkingImageSeqs([m(1, "queued"), m(2, "queued"), m(3, "pending")], 2)).toEqual([2, 3]);
    const waiting = [10, 11, 12, 13, 14].map((s) => m(s, "queued"));
    expect(checkingImageSeqs([...waiting, m(60, "pending")])).toEqual([11, 12, 13, 14, 60]);
    expect(checkingImageSeqs([m(1, "pending")], 0)).toEqual([]);
  });
});

describe("checkingRefreshDelay", () => {
  it("re-reads every ten seconds for two minutes, then slows down for photos awaiting a moderator", () => {
    expect(checkingRefreshDelay(0)).toBe(CHECKING_REFRESH_MS);
    expect(checkingRefreshDelay(11)).toBe(CHECKING_REFRESH_MS);
    expect(checkingRefreshDelay(12)).toBe(60_000);
    expect(checkingRefreshDelay(21)).toBe(60_000);
    expect(checkingRefreshDelay(22)).toBe(300_000);
    expect(checkingRefreshDelay(5000)).toBe(300_000);
    // The first hour: 12 quick reads, 10 a minute apart, then 9 or 10 five minutes apart.
    let t = 0;
    let reads = 0;
    for (let i = 0; t + checkingRefreshDelay(i) <= 3_600_000; i += 1) {
      t += checkingRefreshDelay(i);
      reads += 1;
    }
    expect(reads).toBeLessThanOrEqual(32);
  });
});
