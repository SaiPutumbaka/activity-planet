import { afterEach, describe, expect, it, vi } from "vitest";

const success = vi.fn();
const error = vi.fn();
vi.mock("sonner", () => ({ toast: { success, error } }));
vi.mock("@/lib/site", () => ({ SITE_URL: "https://activityplanet.example" }));

const { inviteText, inviteUrl, shareInvite, shareLink } = await import("../share");

afterEach(() => {
  vi.unstubAllGlobals();
  success.mockReset();
  error.mockReset();
});

describe("invite link (D-046)", () => {
  it("is the same /join link for everyone, with no member id or tracking parameter", () => {
    expect(inviteUrl()).toBe("https://activityplanet.example/join");
    expect(inviteUrl()).not.toMatch(/[?#]/);
  });

  it("names the member's own handle, and only a well-formed one", () => {
    expect(inviteText("sai_p")).toBe(
      "Join me on Activity Planet, I'm @sai_p there. Pick what you're into and see places and plans near you.",
    );
    expect(inviteText("@sai_p")).toContain("I'm @sai_p there");
    expect(inviteText(null)).toBe(
      "Join me on Activity Planet. Pick what you're into and see places and plans near you.",
    );
    expect(inviteText("x")).not.toContain("@");
    expect(inviteText("bad handle <a>")).not.toContain("@");
  });

  it("uses the share sheet with the message when there is one", async () => {
    const share = vi.fn().mockResolvedValue(undefined);
    vi.stubGlobal("navigator", { share, canShare: () => true });
    await shareInvite("sai_p");
    expect(share).toHaveBeenCalledWith({
      url: "https://activityplanet.example/join",
      title: "Activity Planet",
      text: inviteText("sai_p"),
    });
  });

  it("copies the message and the link together without a share sheet", async () => {
    const writeText = vi.fn().mockResolvedValue(undefined);
    vi.stubGlobal("navigator", { clipboard: { writeText } });
    await shareInvite("sai_p");
    expect(writeText).toHaveBeenCalledWith(
      `${inviteText("sai_p")} https://activityplanet.example/join`,
    );
    expect(success).toHaveBeenCalledWith("Invite copied. Paste it in a message.");
  });

  it("leaves a plain share link as it was", async () => {
    const writeText = vi.fn().mockResolvedValue(undefined);
    vi.stubGlobal("navigator", { clipboard: { writeText } });
    await shareLink({ url: "https://activityplanet.example/e/1", title: "Run" });
    expect(writeText).toHaveBeenCalledWith("https://activityplanet.example/e/1");
    expect(success).toHaveBeenCalledWith("Link copied.");
  });
});
