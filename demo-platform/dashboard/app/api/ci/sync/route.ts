import { NextRequest, NextResponse } from "next/server";
import { error, json, translateError } from "@/lib/api";
import { clientIp, checkRateLimitByIp, recordIpFailure } from "@/lib/ratelimit";
import { env } from "@/lib/env";
import { verifyGithubActionsToken } from "@/lib/github-oidc";
import type { GithubActionsClaims } from "@/lib/github-oidc";
import { branchTenantId, isValidId } from "@/lib/util";
import { syncBranchTenant } from "@/lib/tenant-actions";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

export async function POST(req: NextRequest): Promise<NextResponse> {
  const ip = clientIp(req.headers);
  const rate = checkRateLimitByIp(ip);
  if (!rate.allowed) {
    return NextResponse.json(
      { error: "too many attempts" },
      { status: 429, headers: { "Retry-After": String(Math.ceil(rate.retryAfterMs / 1000)) } },
    );
  }

  const trustedRepos = env.ciTrustedRepos;
  if (trustedRepos.length === 0) return error(403, "CI sync is disabled");

  const bearer = /^Bearer\s+(\S+)$/i.exec(req.headers.get("authorization") ?? "");
  if (!bearer?.[1]) {
    recordIpFailure(ip);
    return error(401, "unauthorized");
  }

  let claims: GithubActionsClaims | null;
  try {
    claims = await verifyGithubActionsToken(bearer[1], { audience: env.ciOidcAudience });
  } catch {
    return error(503, "GitHub OIDC verification unavailable");
  }
  if (!claims) {
    recordIpFailure(ip);
    return error(401, "unauthorized");
  }

  const trustedRepo = trustedRepos.find(
    (entry) => entry.repository.toLowerCase() === claims.repository.toLowerCase(),
  );
  if (!trustedRepo) {
    recordIpFailure(ip);
    return error(403, "repository is not trusted for CI sync");
  }

  const refPrefix = "refs/heads/";
  const branch = claims.ref.startsWith(refPrefix) ? claims.ref.slice(refPrefix.length) : "";
  if (claims.ref_type !== "branch" || !/^(workshop|demo)-/.test(branch)) {
    recordIpFailure(ip);
    return error(403, "branch is not allowed for CI sync");
  }

  const id = branchTenantId(branch, trustedRepo.tenantPrefix);
  if (!isValidId(id) || id === "main") {
    recordIpFailure(ip);
    return error(403, "branch does not map to an allowed tenant");
  }

  try {
    const result = await syncBranchTenant({
      id,
      branch,
      actor: `ci:${claims.repository}@${branch}`,
    });
    if (result.isError) return error(result.status, (result.body as { error: string }).error);
    const body = result.body;
    return json(
      body && typeof body === "object" && !Array.isArray(body) ? { ...body, id } : body,
      result.status,
    );
  } catch (err) {
    return translateError(err);
  }
}
