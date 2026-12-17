import { IMPRESSUM, IMPRESSUM_ADDRESS, impressumReady } from "@ap/core/site";

export { IMPRESSUM, IMPRESSUM_ADDRESS, impressumReady };

/**
 * Whether /impressum renders: always once the address is filled (packages/core/src/config/site.ts);
 * before that only outside production, so the draft can be checked with `next dev` but a
 * production build serves a 404.
 */
export function impressumVisible(
  address: string = IMPRESSUM_ADDRESS,
  env: string | undefined = process.env.NODE_ENV,
): boolean {
  return impressumReady(address) || env !== "production";
}
