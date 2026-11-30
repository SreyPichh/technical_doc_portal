import { sql } from "drizzle-orm";
import { db } from "@/server/db";

export const runtime = "nodejs";

/**
 * Public health check used by the keep-alive job (.github/workflows/keepalive.yml).
 * Runs a trivial query so the database also counts as active (a free Supabase project pauses after
 * a week without activity). Reveals nothing beyond "up" or "down".
 */
export async function GET() {
  try {
    await db.execute(sql`select 1`);
    return Response.json({ status: "ok" }, { headers: { "Cache-Control": "no-store" } });
  } catch {
    return Response.json({ status: "database unavailable" }, { status: 503, headers: { "Cache-Control": "no-store" } });
  }
}
