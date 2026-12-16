import { NextRequest } from "next/server";
import { withSession, json, error } from "@/lib/api";
import { redeployTenant } from "@/lib/tenant-actions";
import type { RedeployRequest } from "@/lib/types";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

export const POST = withSession(async (req: NextRequest, { actor, params }) => {
  const id = params?.id;
  if (!id) return error(400, "missing id");

  const body = (await req.json().catch(() => ({}))) as RedeployRequest;
  const imageTag =
    typeof body.image_tag === "string" && body.image_tag.trim() ? body.image_tag.trim() : undefined;
  const requestedBranch =
    typeof body.branch === "string" && body.branch.trim() ? body.branch.trim() : undefined;

  const result = await redeployTenant({ id, actor, requestedBranch, imageTag });
  if (result.isError) return error(result.status, (result.body as { error: string }).error);
  return json(result.body, result.status);
});
