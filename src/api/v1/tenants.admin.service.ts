import { readdir, rm } from "node:fs/promises";
import { join } from "node:path";
import { Prisma, type PrismaClient } from "@/../generated/prisma/client";
import logger from "@/api/lib/logger";
import basePrisma from "@/api/lib/prisma";
import config from "@/config";
import { sweepCheckpoints } from "@/graph/checkpoint-sweep";
import { getCheckpointPool } from "@/graph/checkpointer";
import { ForbiddenError, NotFoundError } from "@/lib/errors";
import { isAdminRole, type ScopedDb, type TenantContext } from "@/lib/tenancy";
import { asSuperAdminOn, runScopedOn } from "@/lib/tenancy/multi-tenant";
import { auditMutationOn } from "@/modules/audit/service";
import {
  deleteBatch,
  disconnectChatwootDeployment,
} from "@/modules/chatwoot/management";
import type { TenantCreate, TenantDto, TenantUpdate } from "./tenants.service";
import {
  assertTenantSlugAvailable,
  assertTenantUpdatable,
  TENANT_SELECT,
  toDto,
} from "./tenants.service";

const TENANT_REMOVAL_TABLES = [
  "message_reply_claims",
  "execution_logs",
  "llm_usage",
  "scheduler_jobs",
  "outbound_webhook_deliveries",
  "agent_turn_deliveries",
] as const;

const SWEEP_COMMIT_MARGIN_MS = 1_000;

// Tenant management is available in this fork. Tenant updates remain scoped for tenant admins,
// while SUPER_ADMIN can target any tenant. Deletion is fleet-admin-only and uses the route's
// name/password confirmation before the database's tenant cascades remove associated data.

export async function updateTenant(
  ctx: TenantContext,
  id: bigint,
  patch: TenantUpdate,
  base: PrismaClient = basePrisma,
): Promise<TenantDto> {
  if (!isAdminRole(ctx.role)) throw new ForbiddenError();

  const data = assertTenantUpdatable(patch);
  const update = async (db: ScopedDb) => {
    const existing = await db.tenant.findUnique({
      where: { id },
      select: { id: true, name: true },
    });
    if (!existing) {
      throw new NotFoundError("Tenant not found", "errors.tenantNotFound");
    }

    const row = await db.tenant.update({
      where: { id },
      data,
      select: TENANT_SELECT,
    });
    if (existing.name !== row.name) {
      await auditMutationOn(db, ctx, id, {
        action: "tenant.update",
        target: id.toString(),
        before: { name: existing.name },
        after: { name: row.name },
      });
    }
    return toDto(row);
  };

  return ctx.role === "SUPER_ADMIN"
    ? asSuperAdminOn(base, update)
    : runScopedOn(base, ctx, update);
}

export async function createTenant(
  ctx: TenantContext,
  input: TenantCreate,
  base: PrismaClient = basePrisma,
): Promise<TenantDto> {
  // Only SUPER_ADMIN may provision tenants (the controller gates on requireRole too, but this
  // defense-in-depth keeps the service safe when called bypassing the HTTP layer, e.g. tests).
  if (ctx.role !== "SUPER_ADMIN") {
    throw new ForbiddenError();
  }
  // The same pre-check the update path uses: the row is refused before the INSERT collides.
  await assertTenantSlugAvailable(input.slug, base);

  const row = await asSuperAdminOn(base, async (db) => {
    const tenant = await db.tenant.create({
      data: { name: input.name, slug: input.slug },
      select: TENANT_SELECT,
    });
    await auditMutationOn(db, ctx, null, {
      action: "tenant.create",
      target: tenant.id.toString(),
      after: { name: tenant.name, slug: tenant.slug },
    });
    return tenant;
  });
  return toDto(row);
}

export async function deleteTenant(
  ctx: TenantContext,
  id: bigint,
  base: PrismaClient = basePrisma,
): Promise<void> {
  if (ctx.role !== "SUPER_ADMIN") throw new ForbiddenError();

  const tenant = await asSuperAdminOn(base, (db) =>
    db.tenant.findUnique({
      where: { id },
      select: { id: true },
    }),
  );
  if (!tenant) {
    throw new NotFoundError("Tenant not found", "errors.tenantNotFound");
  }

  const tenantContext = { ...ctx, tenantId: id };
  const checkpointPool = await getCheckpointPool();

  // A deployment can own enough conversations to exceed one transaction's timeout. Reuse its
  // resumable teardown before clearing the other tenant data.
  await disconnectChatwootDeployment(tenantContext, base, undefined, {
    missingOk: true,
  });

  for (const table of TENANT_REMOVAL_TABLES) {
    for (;;) {
      const deleted = await runScopedOn(base, tenantContext, async (db) => {
        await lockTenantForRemoval(db, id);
        return deleteBatch(db, table, Prisma.sql`tenant_id = ${id}`);
      });
      if (deleted === 0) break;
    }
  }

  const commitMargin = Math.min(
    SWEEP_COMMIT_MARGIN_MS,
    Math.floor(config.dbTx.timeoutMs / 5),
  );
  const swept = await sweepCheckpoints(
    checkpointPool,
    `tenant:${id}:`,
    (run) => {
      const openedAt = Date.now();
      return runScopedOn(base, tenantContext, async (db) => {
        await lockTenantForRemoval(db, id);
        return run({
          deadline: openedAt + config.dbTx.timeoutMs - commitMargin,
          beforeCommit: () => lockTenantForRemoval(db, id),
        });
      });
    },
  );
  if (!swept) {
    throw new NotFoundError("Tenant not found", "errors.tenantNotFound");
  }

  await asSuperAdminOn(base, async (db) => {
    const existing = await db.tenant.findUnique({
      where: { id },
      select: { id: true, name: true, slug: true },
    });
    if (!existing) {
      throw new NotFoundError("Tenant not found", "errors.tenantNotFound");
    }

    await auditMutationOn(db, ctx, null, {
      action: "tenant.delete",
      target: id.toString(),
      before: { name: existing.name, slug: existing.slug },
    });
    await db.tenant.delete({ where: { id } });
  });

  await removeTenantFiles(id);
}

async function lockTenantForRemoval(db: ScopedDb, id: bigint): Promise<void> {
  const rows = await db.$queryRaw<{ id: bigint }[]>`
    SELECT id FROM tenants WHERE id = ${id} FOR NO KEY UPDATE`;
  if (rows.length === 0) {
    throw new NotFoundError("Tenant not found", "errors.tenantNotFound");
  }
}

async function removeTenantFiles(id: bigint): Promise<void> {
  const tenantDirectory = join(config.documentsStorageDir, id.toString());
  await rm(tenantDirectory, { recursive: true, force: true }).catch((error) => {
    logger.warn(
      { tenantId: id.toString(), error },
      "tenant removal: could not remove stored document files",
    );
  });

  const companyDirectory = join(config.documentsStorageDir, "company");
  const tenantLogo = new RegExp(`^${id}-logo-[a-f0-9]{16}\\.(png|jpg)$`);
  const filenames = await readdir(companyDirectory).catch((error) => {
    logger.warn(
      { tenantId: id.toString(), error },
      "tenant removal: could not list stored company logos",
    );
    return [];
  });
  await Promise.all(
    filenames
      .filter((filename) => tenantLogo.test(filename))
      .map((filename) =>
        rm(join(companyDirectory, filename), { force: true }).catch((error) => {
          logger.warn(
            { tenantId: id.toString(), error },
            "tenant removal: could not remove a stored company logo",
          );
        }),
      ),
  );
}
