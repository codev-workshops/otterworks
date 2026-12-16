import { NextRequest } from "next/server";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { verifyGithubActionsToken } from "@/lib/github-oidc";
import { appendAudit, checkout, getTenant } from "@/lib/control";
import { activeRunnerJob, createRunnerJob } from "@/lib/jobs";
import { POST } from "@/app/api/ci/sync/route";

vi.mock("@/lib/github-oidc", () => ({
  verifyGithubActionsToken: vi.fn(),
}));
vi.mock("@/lib/control", () => ({
  appendAudit: vi.fn(),
  checkout: vi.fn(),
  extend: vi.fn(),
  getTenant: vi.fn(),
}));
vi.mock("@/lib/jobs", () => ({
  activeRunnerJob: vi.fn(),
  createRunnerJob: vi.fn(),
}));
vi.mock("@/lib/k8s", () => ({
  setNamespaceExpiry: vi.fn(),
}));
vi.mock("@/lib/ratelimit", () => ({
  clientIp: vi.fn(() => "127.0.0.1"),
  checkRateLimitByIp: vi.fn(() => ({ allowed: true, retryAfterMs: 0, remaining: 5 })),
  recordIpFailure: vi.fn(),
}));

const claims = {
  repository: "trusted/repo",
  ref: "refs/heads/workshop-alice",
  ref_type: "branch",
  sub: "repo:trusted/repo:ref:refs/heads/workshop-alice",
};

const tenant = {
  id: "alice",
  status: "deploying" as const,
  owner: "ci",
  branch: "workshop-alice",
  tier: "A" as const,
  dbName: "otterworks_alice",
  namespace: "otterworks-alice",
  createdAt: 1_700_000_000,
  expiresAt: 1_700_259_200,
  lastSeenAt: 1_700_000_000,
};

function request(body?: unknown): NextRequest {
  return new NextRequest("http://localhost/api/ci/sync", {
    method: "POST",
    headers: {
      authorization: "Bearer signed-token",
      ...(body === undefined ? {} : { "content-type": "application/json" }),
    },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
}

describe("POST /api/ci/sync", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    process.env.CI_TRUSTED_REPOS = "trusted/repo";
    vi.mocked(verifyGithubActionsToken).mockResolvedValue(claims);
    vi.mocked(getTenant).mockResolvedValue(null);
    vi.mocked(checkout).mockResolvedValue(tenant);
    vi.mocked(createRunnerJob).mockResolvedValue("deploy-job");
    vi.mocked(activeRunnerJob).mockResolvedValue(null);
  });

  it("rejects an untrusted repository", async () => {
    vi.mocked(verifyGithubActionsToken).mockResolvedValue({
      ...claims,
      repository: "attacker/repo",
    });

    const response = await POST(request());
    expect(response.status).toBe(403);
    expect(getTenant).not.toHaveBeenCalled();
  });

  it("disables CI sync when no trusted repositories are configured", async () => {
    process.env.CI_TRUSTED_REPOS = "";

    const response = await POST(request());
    expect(response.status).toBe(403);
    expect(verifyGithubActionsToken).not.toHaveBeenCalled();
  });

  it.each(["main", "feature-alice"])("rejects disallowed branch %s", async (branch) => {
    vi.mocked(verifyGithubActionsToken).mockResolvedValue({
      ...claims,
      ref: `refs/heads/${branch}`,
      sub: `repo:trusted/repo:ref:refs/heads/${branch}`,
    });

    const response = await POST(request());
    expect(response.status).toBe(403);
    expect(getTenant).not.toHaveBeenCalled();
  });

  it("rejects a branch resolving to the reserved main tenant", async () => {
    const branch = "workshop-main";
    vi.mocked(verifyGithubActionsToken).mockResolvedValue({
      ...claims,
      ref: `refs/heads/${branch}`,
      sub: `repo:trusted/repo:ref:refs/heads/${branch}`,
    });

    const response = await POST(request());
    expect(response.status).toBe(403);
    expect(getTenant).not.toHaveBeenCalled();
  });

  it("returns 409 when the tenant is already bound to another branch", async () => {
    vi.mocked(getTenant).mockResolvedValue({
      ...tenant,
      branch: "demo-alice",
    });

    const response = await POST(request());
    expect(response.status).toBe(409);
    expect((await response.json()).error).toContain("not 'workshop-alice'");
    expect(activeRunnerJob).not.toHaveBeenCalled();
  });

  it("derives the tenant from verified claims and ignores request body fields", async () => {
    const response = await POST(
      request({ id: "other-tenant", branch: "demo-attacker", image_tag: "untrusted" }),
    );

    expect(response.status).toBe(201);
    expect(checkout).toHaveBeenCalledWith(
      expect.objectContaining({
        id: "alice",
        owner: "ci",
        branch: "workshop-alice",
        tier: "A",
        ttlSeconds: 72 * 60 * 60,
        persistent: false,
      }),
    );
    expect(createRunnerJob).toHaveBeenCalledWith(
      expect.objectContaining({
        tenantId: "alice",
        branch: "workshop-alice",
        ttl: "72h",
      }),
    );
    expect(appendAudit).toHaveBeenCalledWith(
      expect.objectContaining({
        tenantId: "alice",
        actor: "ci:trusted/repo@workshop-alice",
      }),
    );
  });

  it("applies the configured repository tenant prefix", async () => {
    process.env.CI_TRUSTED_REPOS = "trusted/repo=gtm";

    const response = await POST(request());
    expect(response.status).toBe(201);
    expect(checkout).toHaveBeenCalledWith(expect.objectContaining({ id: "gtm-alice" }));
  });
});
