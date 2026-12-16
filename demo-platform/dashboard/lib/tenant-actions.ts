import { appendAudit, checkout, extend, getTenant } from "@/lib/control";
import { env } from "@/lib/env";
import { activeRunnerJob, createRunnerJob } from "@/lib/jobs";
import { setNamespaceExpiry } from "@/lib/k8s";
import { secondsToTtl, ttlToSeconds } from "@/lib/util";
import type { TenantTier } from "@/lib/types";

export interface TenantActionResult {
  status: number;
  body: unknown;
  isError?: boolean;
}

function failure(status: number, message: string): TenantActionResult {
  return { status, body: { error: message }, isError: true };
}

export async function createTenantAndDeploy(input: {
  id: string;
  owner: string;
  branch: string;
  tier: TenantTier;
  imageTag?: string;
  ttl: string;
  ttlSeconds: number;
  hostSuffix: string;
  persistent: boolean;
  actor: string;
}): Promise<TenantActionResult> {
  const tenant = await checkout({
    id: input.id,
    owner: input.owner,
    branch: input.branch,
    tier: input.tier,
    imageTag: input.imageTag,
    ttlSeconds: input.ttlSeconds,
    hostSuffix: input.hostSuffix,
    persistent: input.persistent,
  });

  await appendAudit({
    tenantId: input.id,
    action: "checkout",
    actor: input.actor,
    detail: `branch=${input.branch} tier=${input.tier} ttl=${input.ttl}`,
  });

  try {
    await createRunnerJob({
      action: "deploy",
      tenantId: input.id,
      branch: input.branch,
      tier: input.tier,
      imageTag: input.imageTag,
      ttl: input.ttl,
      hostSuffix: input.hostSuffix,
    });
  } catch (err) {
    await appendAudit({
      tenantId: input.id,
      action: "deploy_fail",
      actor: input.actor,
      detail: err instanceof Error ? err.message : "job create failed",
    });
    return {
      status: 202,
      body: { tenant, warning: "deploy job not enqueued (runner not configured)" },
    };
  }

  return { status: 201, body: tenant };
}

export async function redeployTenant(input: {
  id: string;
  actor: string;
  requestedBranch?: string;
  imageTag?: string;
  extendForCi?: boolean;
}): Promise<TenantActionResult> {
  const tenant = await getTenant(input.id);
  if (!tenant) return failure(404, "not found");
  if (tenant.status === "draining" || tenant.status === "free") {
    return failure(409, `tenant '${input.id}' is ${tenant.status}; check it out before redeploying`);
  }

  if (input.requestedBranch && input.requestedBranch !== tenant.branch) {
    return failure(
      409,
      `tenant '${input.id}' is deployed from '${tenant.branch ?? "(none)"}', not '${input.requestedBranch}'`,
    );
  }

  const inFlight = await activeRunnerJob(input.id, "deploy");
  if (inFlight) return failure(409, `deploy already running for '${input.id}' (${inFlight})`);

  const remaining = Math.max(300, tenant.expiresAt - Math.floor(Date.now() / 1000));
  const ttl = tenant.persistent || tenant.pinned ? "never" : secondsToTtl(remaining);
  let jobName: string;
  try {
    jobName = await createRunnerJob({
      action: "deploy",
      tenantId: input.id,
      branch: tenant.branch,
      tier: tenant.tier,
      imageTag: input.imageTag,
      ttl,
      hostSuffix: hostSuffixOf(tenant.url) ?? env.hostSuffix,
      redeploy: true,
    });
  } catch (err) {
    await appendAudit({
      tenantId: input.id,
      action: "deploy_fail",
      actor: input.actor,
      detail: err instanceof Error ? err.message : "job create failed",
    });
    throw err;
  }

  await appendAudit({
    tenantId: input.id,
    action: "redeploy",
    actor: input.actor,
    detail: `branch=${tenant.branch ?? "-"} image_tag=${input.imageTag ?? "-"} job=${jobName}`,
  });

  if (input.extendForCi && !tenant.persistent && !tenant.pinned) {
    const cdTtl = 72 * 60 * 60;
    if (Math.floor(Date.now() / 1000) + cdTtl > tenant.expiresAt) {
      const expiresAt = await extend(input.id, cdTtl);
      try {
        await setNamespaceExpiry(tenant.namespace || `otterworks-${input.id}`, expiresAt);
      } catch (err) {
        const message = err instanceof Error ? err.message : String(err);
        return failure(
          502,
          `extended but namespace expiry not updated (the namespace reaper still uses the old one): ${message}`,
        );
      }
      await appendAudit({
        tenantId: input.id,
        action: "extend",
        actor: input.actor,
        detail: "ttl=72h",
      });
    }
  }

  return {
    status: 200,
    body: { ok: true, job: jobName, branch: tenant.branch, imageTag: input.imageTag, ttl },
  };
}

export async function syncBranchTenant(input: {
  id: string;
  branch: string;
  actor: string;
}): Promise<TenantActionResult> {
  const tenant = await getTenant(input.id);
  if (!tenant || tenant.status === "free") {
    if (input.id === "main") {
      return failure(
        409,
        "the perpetual tenant 'main' does not exist; create it with: tenant.sh checkout main main never",
      );
    }
    const ttl = "72h";
    const ttlSeconds = ttlToSeconds(ttl);
    if (ttlSeconds === null) throw new Error("invalid configured CI TTL");
    return createTenantAndDeploy({
      id: input.id,
      owner: "ci",
      branch: input.branch,
      tier: "A",
      ttl,
      ttlSeconds,
      hostSuffix: env.hostSuffix,
      persistent: false,
      actor: input.actor,
    });
  }

  return redeployTenant({
    id: input.id,
    actor: input.actor,
    requestedBranch: input.branch,
    extendForCi: true,
  });
}

function hostSuffixOf(url?: string): string | undefined {
  if (!url) return undefined;
  try {
    const host = new URL(url).hostname;
    const dot = host.indexOf(".");
    return dot === -1 ? undefined : host.slice(dot + 1);
  } catch {
    return undefined;
  }
}
