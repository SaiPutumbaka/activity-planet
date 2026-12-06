// Chat photos (migrations 71 to 74, meta.chat_images on): A sends B a small plain landscape
// picture drawn in the browser (sky, hills, a sun; nothing else is ever uploaded). A sees it at
// once as "Photo is being checked"; B never sees it until image-guard's pHash check and the
// Sightengine classifier pass, then it shows for both; B reports it, which files the evidence
// row the next image-guard sweep copies into chat-evidence (checked on staging with counts, not
// here). Needs the Sightengine keys on the project. Two accounts at 390x844 (1280x800 with
// E2E_VIEWPORT=desktop); reuses the DM of 07-messaging.mjs (a request is sent and accepted when
// there is none). The photo carries a caption unique to the run and every check looks at that
// bubble only. A's open copy must clear without a reload. Output names steps only, never user
// rows.
import {
  env,
  skipUnless,
  loadPlaywright,
  openContext,
  shot,
  signIn,
  makeRunner,
  assertNoHorizontalScroll,
  MAIN_VIEWPORT,
} from "./lib.mjs";

skipUnless(
  env.email && env.password && env.emailB && env.passwordB,
  "E2E_EMAIL/_B and E2E_PASSWORD/_B are not set",
);
const pw = loadPlaywright();
skipUnless(pw, "playwright is not installed");

const browser = await pw.chromium.launch();
const A = await openContext(browser, MAIN_VIEWPORT);
const B = await openContext(browser, MAIN_VIEWPORT);
const pa = A.page;
const pb = B.page;
const r = makeRunner("chat-images");
const stamp = Date.now().toString(36);
const VERDICT_MS = Number(process.env.E2E_VERDICT_MS || 240000);

let aName = "";
let bName = "";
let bHandle = "";
let convPath = "";

async function whoAmI(page) {
  await page.goto(`${env.base}/you`);
  const sec = page.locator("main section").first();
  await sec.locator("p").nth(1).waitFor({ timeout: 20000 });
  const name = (await sec.locator("p").nth(0).innerText()).trim();
  const handle = (await sec.locator("p").nth(1).innerText()).trim().replace(/^@/, "");
  return { name, handle };
}

/** A plain landscape JPEG drawn in the browser: sky, two hills, a sun. */
async function landscapeJpeg() {
  const p = await browser.newPage({ viewport: { width: 640, height: 400 } });
  await p.setContent(`<body style="margin:0"><svg width="640" height="400" xmlns="http://www.w3.org/2000/svg">
    <defs><linearGradient id="s" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0" stop-color="#7dd3fc"/><stop offset="1" stop-color="#e0f2fe"/></linearGradient></defs>
    <rect width="640" height="400" fill="url(#s)"/>
    <circle cx="500" cy="90" r="42" fill="#fde047"/>
    <path d="M0 300 Q160 190 320 290 T640 260 V400 H0Z" fill="#4ade80"/>
    <path d="M0 340 Q200 270 400 340 T640 330 V400 H0Z" fill="#16a34a"/>
  </svg></body>`);
  const buf = await p.screenshot({ type: "jpeg", quality: 85 });
  await p.close();
  return buf;
}

const composer = (page) => page.getByRole("textbox", { name: "Message" });
const history = (page) => page.getByRole("list", { name: "Conversation history" });

await r.step("sign in both accounts", async () => {
  await signIn(pa, env.email, env.password);
  await signIn(pb, env.emailB, env.passwordB);
});

await r.step("read names and handles", async () => {
  const a = await whoAmI(pa);
  const b = await whoAmI(pb);
  aName = a.name;
  bName = b.name;
  bHandle = b.handle;
  if (!aName || !bName || !bHandle) throw new Error("could not read the You tab");
});

await r.step("A opens the DM with B (a request is sent and accepted when needed)", async () => {
  await pa.goto(`${env.base}/chats/new`);
  await pa.getByLabel("Search by handle").fill(bHandle);
  await pa.getByRole("button", { name: `Message ${bName}` }).click({ timeout: 20000 });
  await pa.waitForURL((u) => /^\/chats\/[0-9a-f-]{36}$/.test(u.pathname), { timeout: 20000 });
  convPath = new URL(pa.url()).pathname;
  await composer(pa).or(pa.getByRole("status")).first().waitFor({ timeout: 20000 });
  const request = await pa
    .getByText("This is a message request")
    .isVisible()
    .catch(() => false);
  if (request) {
    await composer(pa).fill(`Hello for the photo check ${stamp}`);
    await composer(pa).press("Enter");
    await pb.goto(`${env.base}${convPath}`);
    await pb.getByRole("button", { name: "Accept" }).click({ timeout: 20000 });
    await composer(pb).waitFor({ timeout: 15000 });
    await pa.reload();
  }
  await composer(pa).waitFor({ timeout: 20000 });
});

await r.step("the photo button shows while chat images are on", async () => {
  await pa.getByRole("button", { name: "Send a photo" }).waitFor({ timeout: 20000 });
  await shot(pa, "chatimg-01-composer");
  await assertNoHorizontalScroll(pa, "conversation with the photo button");
});

// The new photo is found by its caption (unique to this run), never by counting photos: older
// photos in the same DM render their <img> only once their signed URL loads, so a count taken
// right after a reload can be short and make an old photo look new (the Nov 9 desktop failure).
const caption = `Photo check ${stamp}`;
const newBubble = (page) => history(page).getByRole("listitem").filter({ hasText: caption });
const isPending = async (page) =>
  (await newBubble(page).getByText("Photo is being checked").count()) > 0;
// Whether A's own copy ever showed the checking label for the new photo.
let sawLabel = false;

await r.step("A sends a plain landscape photo; A sees it as being checked", async () => {
  // B's copy of the conversation is open first, so B's look right after the send is quick.
  await pb.goto(`${env.base}${convPath}`);
  await composer(pb).waitFor({ timeout: 20000 });
  await composer(pa).fill(caption);
  await pa.locator('input[type="file"][accept="image/*"]').setInputFiles({
    name: "landscape.jpg",
    mimeType: "image/jpeg",
    buffer: await landscapeJpeg(),
  });
  await newBubble(pa).first().waitFor({ timeout: 30000 });
  // The pending label shows on A's own copy until both checks pass (it can clear quickly).
  const pending = await newBubble(pa)
    .getByText("Photo is being checked")
    .waitFor({ timeout: 5000 })
    .then(() => true)
    .catch(() => false);
  await shot(pa, "chatimg-02-sender-pending");
  sawLabel = pending;
  if (!pending)
    console.log("NOTE chat-images / pending: the verdict came before the label was seen");
});

await r.step("B does not see it while it is being checked", async () => {
  // B looks first (after its history has rendered), then A's state is read fresh from the
  // server: when it is still labelled after B's look, B's look happened before the verdict, so
  // B must not have had the photo. When the verdict came first (the classifier can answer
  // within seconds) the hide rule is not proven by this run and the run says so in a NOTE; the
  // rule itself is enforced and tested in the database (supabase/tests, get_messages and the
  // storage policy).
  await pb.reload();
  await composer(pb).waitFor({ timeout: 20000 });
  await history(pb).getByRole("listitem").first().waitFor({ timeout: 20000 });
  const early = await newBubble(pb).count();
  // The fresh read happens in a second tab of A, so A's first tab is never reloaded and the next
  // step really tests that an open copy clears by itself.
  const pa2 = await A.context.newPage();
  await pa2.goto(`${env.base}${convPath}`);
  await composer(pa2).waitFor({ timeout: 20000 });
  await newBubble(pa2).first().waitFor({ timeout: 20000 });
  const stillPending = await isPending(pa2);
  await pa2.close();
  if (stillPending && early > 0)
    throw new Error("B saw the new photo while A's copy was still being checked");
  // Never labelled for A and already with B at B's first look: either the verdict was very fast
  // (a slow upload can hide the label) or the check did not run. The browser cannot tell these
  // apart, so the run says so; the rule itself is enforced and tested in the database.
  if (!sawLabel && early > 0)
    console.log(
      "NOTE chat-images / hidden while checked: A's copy never showed the label and B had the photo at its first look (a very fast verdict, or the check did not run): look at image-guard if this repeats",
    );
  else if (!stillPending)
    console.log(
      "NOTE chat-images / hidden while checked: the verdict came before B's first look, not proven this run",
    );
  await shot(pb, "chatimg-03a-recipient-pending");
});

await r.step("A's open copy clears by itself once it passes (no reload)", async () => {
  // The label follows the msg_update signal, and the conversation re-reads its own photos
  // that are still being checked, so the sender never needs a reload.
  // The sender's own copy shows the photo dimmed under the label while checked, so wait for the
  // label to go, then for the photo.
  const cleared = await newBubble(pa)
    .getByText("Photo is being checked")
    .waitFor({ state: "detached", timeout: VERDICT_MS })
    .then(() => true)
    .catch(() => false);
  // A photo also stays labelled, by design, while it waits for a moderator: past 5 checked
  // photos per sender in 24 hours, or once the project's daily check budget is spent (migration
  // 78; staging allows 20 operations a day, about 5 photos). The flow cannot tell that from a
  // broken check, so the failure says so.
  if (!cleared)
    throw new Error(
      `A's open copy is still labelled after ${VERDICT_MS / 1000}s without a reload. ` +
        "If account A sent 5 photos in the last 24 hours, or today's photo-check budget is spent, " +
        "the photo is waiting for a moderator by design: run this flow again tomorrow",
    );
  await newBubble(pa).getByRole("img", { name: "Photo" }).waitFor({ timeout: 20000 });
  await shot(pa, "chatimg-04-sender-visible");
});

await r.step("B sees it once it passes", async () => {
  const t0 = Date.now();
  let seen = false;
  while (!seen && Date.now() - t0 < 60000) {
    await pb.reload();
    await composer(pb).waitFor({ timeout: 20000 });
    seen = await newBubble(pb)
      .getByRole("img", { name: "Photo" })
      .waitFor({ timeout: 15000 })
      .then(() => true)
      .catch(() => false);
  }
  if (!seen) throw new Error("no visible photo for B after A's copy passed");
  await newBubble(pb).first().scrollIntoViewIfNeeded();
  await shot(pb, "chatimg-03-recipient-visible");
});

await r.step("A's copy is not labelled after a reload either", async () => {
  await pa.reload();
  await composer(pa).waitFor({ timeout: 20000 });
  await newBubble(pa).getByRole("img", { name: "Photo" }).waitFor({ timeout: 20000 });
  if (await isPending(pa)) throw new Error("A's copy is labelled after a reload");
});

await r.step("B reports the photo (the evidence row for the copy)", async () => {
  await newBubble(pb)
    .getByRole("button", { name: new RegExp(`^Options for the message from ${aName}`) })
    .first()
    .click({ timeout: 20000 });
  const dialog = pb.getByRole("dialog");
  await dialog.getByRole("button", { name: "Report message" }).click();
  await dialog.getByRole("radio").first().check();
  await dialog.getByLabel("Details (optional)").fill("QA e2e photo report, please ignore.");
  await shot(pb, "chatimg-05-report");
  await dialog.getByRole("button", { name: "Send report" }).click();
  await pb
    .getByText(/A moderator will look at it|already reported/)
    .first()
    .waitFor({ timeout: 15000 });
});

for (const [who, ctx] of [
  ["A", A],
  ["B", B],
]) {
  console.log(
    ctx.problems.length
      ? `PROBLEMS (chat-images ${who}):\n  ${[...new Set(ctx.problems)].join("\n  ")}`
      : `PROBLEMS (chat-images ${who}): none`,
  );
}
const failed = r.done();
await A.context.close();
await B.context.close();
await browser.close();
process.exit(failed ? 1 : 0);
