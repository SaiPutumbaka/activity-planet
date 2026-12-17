import { IMPRESSUM, impressumReady } from "@ap/core/site";

export { IMPRESSUM, impressumReady };

/**
 * Whether /impressum renders: always once the name and the address are filled
 * (packages/core/src/config/site.ts); before that only outside production, so the draft can be
 * checked with `next dev` but a production build serves a 404.
 */
export function impressumVisible(
  details = IMPRESSUM,
  env: string | undefined = process.env.NODE_ENV,
): boolean {
  return impressumReady(details) || env !== "production";
}
