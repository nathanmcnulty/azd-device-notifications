import { change, conversationFixture, owner, tableError, tenant } from "./conversation-fixture.js";
import { describe, expect, it, vi } from "vitest";
import { createRequire } from "node:module";
import { join } from "node:path";
import { AzureStateRepository, buildQueueUrl, classifyDeliveryReservation } from "../src/repositories.js";
import type { DeviceEvent } from "../src/domain.js";

const requireFromSource = createRequire(join(__dirname, "../src/package.json"));
const { AnonymousCredential, QueueClient } = requireFromSource("@azure/storage-queue");

function repositoryWithHistory(history: object): AzureStateRepository {
  const repository = Object.create(AzureStateRepository.prototype) as AzureStateRepository;
  Object.assign(repository, { ready: Promise.resolve(), history });
  return repository;
}

describe("Azure Queue endpoint normalization", () => {
  it("joins Azure endpoints with exactly one path separator", () => {
    expect(buildQueueUrl("https://storage.queue.core.windows.net/", "device-notifications"))
      .toBe("https://storage.queue.core.windows.net/device-notifications");
    expect(buildQueueUrl("https://storage.queue.core.windows.net", "device-notifications"))
      .toBe("https://storage.queue.core.windows.net/device-notifications");
  });
});

describe("Azure Queue transport boundary", () => {
  const event: DeviceEvent = {
    id: "event-unicode-1",
    type: "deviceRegistered",
    occurredAt: "2026-10-15T18:00:00.000Z",
    severity: "low",
    device: { displayName: "R&D <'lab'> \"quoted\" / 東京 🚀" }
  };

  function repositoryWithQueue(httpClient: { sendRequest: (request: any) => Promise<any> }, updateEntity: () => Promise<void>) {
    const repository = Object.create(AzureStateRepository.prototype) as AzureStateRepository;
    const queue = new QueueClient(
      "https://storage.queue.core.windows.net/device-events",
      new AnonymousCredential(),
      { httpClient, retryOptions: { maxTries: 1 } }
    );
    Object.assign(repository, {
      ready: Promise.resolve(),
      queue,
      fingerprints: { updateEntity }
    });
    return repository;
  }

  it("sends escaped JSON through the SDK and marks published only after an accepted response", async () => {
    let published = false;
    let requestBody = "";
    const repository = repositoryWithQueue({
      async sendRequest(request) {
        expect(published).toBe(false);
        requestBody = String(request.body);
        return { request, headers: request.headers.clone(), status: 201, bodyAsText: "" };
      }
    }, async () => { published = true; });

    await repository.enqueue(event);

    const encodedMessage = requestBody.match(/<MessageText>([^<]+)<\/MessageText>/)?.[1];
    expect(encodedMessage).toBeDefined();
    expect(requestBody).toContain("&lt;");
    expect(requestBody).toContain("&amp;");
    const decodedMessage = encodedMessage!.replaceAll("&quot;", '"').replaceAll("&apos;", "'")
      .replaceAll("&lt;", "<").replaceAll("&gt;", ">").replaceAll("&amp;", "&");
    expect(decodedMessage).toBe(JSON.stringify(event));
    expect(JSON.parse(decodedMessage)).toEqual(event);
    expect(decodedMessage).toContain("\\\"");
    expect(decodedMessage).toContain("東京 🚀");
    expect(published).toBe(true);
  });

  it("propagates a queue failure and does not mark the event published", async () => {
    let published = false;
    const repository = repositoryWithQueue({
      async sendRequest(request) {
        return { request, headers: request.headers.clone(), status: 503, bodyAsText: "temporarily unavailable" };
      }
    }, async () => { published = true; });

    await expect(repository.enqueue(event)).rejects.toThrow();
    expect(published).toBe(false);
  });
});

describe("delivery reservation ownership", () => {
  it("uses the create response ETag even if another worker advances the row before a later read", async () => {
    let currentEtag = "worker-b-send-started";
    const history = {
      createEntity: async () => ({ etag: "worker-a-created" }),
      getEntity: async () => ({ status: "sendStarted", etag: currentEtag }),
      updateEntity: async (_entity: unknown, _mode: string, options: { etag: string }) => {
        if (options.etag !== currentEtag) throw Object.assign(new Error("lost reservation"), { statusCode: 412 });
        currentEtag = "worker-a-send-started";
        return { etag: currentEtag };
      }
    };
    const repository = repositoryWithHistory(history);
    const reservation = await repository.reserveDelivery("event:route");
    expect(reservation).toEqual({ status: "reserved", etag: "worker-a-created" });
    if (reservation.status !== "reserved") throw new Error("Expected a reservation");
    await expect(repository.markDeliveryStarted("event:route", reservation.etag)).rejects.toMatchObject({ statusCode: 412 });
    expect(currentEtag).toBe("worker-b-send-started");
  });

  it("uses the stale-reclaim write ETag even if another worker takes ownership afterward", async () => {
    let currentEtag = "worker-b-send-started";
    let reads = 0;
    const history = {
      createEntity: async () => { throw Object.assign(new Error("exists"), { statusCode: 409 }); },
      getEntity: async () => {
        reads += 1;
        return reads === 1
          ? { status: "reserved", reservedAt: "2000-01-01T00:00:00.000Z", etag: "stale" }
          : { status: "sendStarted", etag: currentEtag };
      },
      updateEntity: async (_entity: unknown, _mode: string, options: { etag: string }) => {
        if (options.etag === "stale") return { etag: "worker-a-reclaimed" };
        if (options.etag !== currentEtag) throw Object.assign(new Error("lost reservation"), { statusCode: 412 });
        currentEtag = "worker-a-send-started";
        return { etag: currentEtag };
      }
    };
    const repository = repositoryWithHistory(history);
    const reservation = await repository.reserveDelivery("event:route");
    expect(reservation).toEqual({ status: "reserved", etag: "worker-a-reclaimed" });
    if (reservation.status !== "reserved") throw new Error("Expected a reservation");
    await expect(repository.markDeliveryStarted("event:route", reservation.etag)).rejects.toMatchObject({ statusCode: 412 });
    expect(currentEtag).toBe("worker-b-send-started");
  });
});

describe("delivery reservation migration", () => {
  const now = Date.parse("2026-08-23T12:02:00.000Z");

  it("recognizes current and legacy delivered shapes", () => {
    expect(classifyDeliveryReservation({ status: "delivered" }, now)).toBe("delivered");
    expect(classifyDeliveryReservation({ sentAt: "2026-08-23T12:00:00.000Z" }, now)).toBe("delivered");
  });

  it("honors a fresh pending reservation through the same two-minute threshold", () => {
    expect(classifyDeliveryReservation({
      status: "pending", reservedAt: "2026-08-23T12:00:00.000Z"
    }, now)).toBe("pending");
    expect(classifyDeliveryReservation({
      status: "pending", reservedAt: "2026-08-23T12:00:00.001Z"
    }, now)).toBe("pending");
  });

  it("recovers only a stale reservation known to precede the provider send", () => {
    expect(classifyDeliveryReservation({
      status: "reserved", reservedAt: "2026-08-23T11:59:59.999Z"
    }, now)).toBeUndefined();
    expect(classifyDeliveryReservation({ status: "reserved", reservedAt: "invalid" }, now)).toBe("pending");
    expect(classifyDeliveryReservation({ status: "pending", reservedAt: "2026-08-23T11:59:59.999Z" }, now))
      .toBe("reviewRequired");
    expect(classifyDeliveryReservation({ status: "sendStarted", reservedAt: "2026-08-23T11:59:59.999Z" }, now))
      .toBe("reviewRequired");
    expect(classifyDeliveryReservation({ status: "pending", reservedAt: "invalid" }, now)).toBe("reviewRequired");
  });
});

describe("conversation identity boundaries", () => {
  it("isolates owners and tenants and removes only the matching routing data", async () => {
    const { state, repository } = conversationFixture();
    const repo = repository();
    const other = "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee";
    await repo.applyInstallation(change("add", "foreign", 1, other));
    expect(await repo.getConversation(owner)).toBeUndefined();
    await repo.applyInstallation(change("add", "current", 2));
    await repo.applyInstallation(change("remove", "previous", 4));
    await repo.applyInstallation(change("remove", "current", 5, owner, other));
    await repo.applyInstallation(change("add", "foreign", 6, owner, other));
    await repo.applyInstallation(change("add", "previous", 3));
    expect(await repo.getConversation(owner)).toMatchObject({ conversation: { id: "current" } });
    await repo.applyInstallation(change("remove", "current", 3));
    expect(await repo.getConversation(owner)).toBeUndefined();
    expect(JSON.parse(state.rows.get(owner)!.value!)).toEqual({ tenantId: tenant, latestAt: change("remove", "previous", 4).at });
    expect(await repo.getConversation(other)).toMatchObject({ conversation: { id: "foreign" } });
  });

  it("rechecks the replacement after a concurrent conditional removal loses its ETag", async () => {
    const { state, repository } = conversationFixture();
    const repo = repository();
    await repo.applyInstallation(change("add", "A", 1));
    const original = state.updateEntity;
    vi.spyOn(state, "updateEntity").mockImplementationOnce(async (...args) => {
      expect(args[2].etag).toBe('"1"');
      await repository().applyInstallation(change("add", "B", 3));
      return original(...args);
    });
    await repo.applyInstallation(change("remove", "A", 2));
    expect(state.version).toBe(2);
    expect(await repo.getConversation(owner)).toMatchObject({ conversation: { id: "B" } });
  });

  it("withholds routing when a simultaneous add wins a first-write collision", async () => {
    const { state, repository } = conversationFixture();
    const original = state.createEntity;
    vi.spyOn(state, "createEntity").mockImplementationOnce(async row => {
      await repository().applyInstallation(change("add", "B", 2));
      return original(row);
    });
    await repository().applyInstallation(change("add", "A", 2));
    expect(state.version).toBe(2);
    expect(await repository().getConversation(owner)).toBeUndefined();
  });

  it("preserves a newer install when a simultaneous-add quarantine loses its ETag", async () => {
    const { state, repository } = conversationFixture();
    await repository().applyInstallation(change("add", "A", 2));
    const original = state.updateEntity;
    vi.spyOn(state, "updateEntity").mockImplementationOnce(async (...args) => {
      await repository().applyInstallation(change("add", "C", 3));
      return original(...args);
    });
    await repository().applyInstallation(change("add", "B", 2));
    expect(state.version).toBe(2);
    expect(await repository().getConversation(owner)).toMatchObject({ conversation: { id: "C" } });
  });

  it("rechecks a concurrent first removal before creating an older reference", async () => {
    const { state, repository } = conversationFixture();
    const original = state.createEntity;
    vi.spyOn(state, "createEntity").mockImplementationOnce(async row => {
      await repository().applyInstallation(change("remove", "A", 3));
      return original(row);
    });
    await repository().applyInstallation(change("add", "A", 2));
    expect(state.version).toBe(1);
    expect(await repository().getConversation(owner)).toBeUndefined();
  });

  it("does not replay uncertain writes or accept wildcard versions", async () => {
    const { state, repository } = conversationFixture();
    await repository().applyInstallation(change("add", "A", 1));
    const write = vi.spyOn(state, "updateEntity").mockRejectedValue(tableError(503));
    await expect(repository().applyInstallation(change("add", "B", 2))).rejects.toMatchObject({ statusCode: 503 });
    state.rows.get(owner)!.etag = "*";
    await expect(repository().applyInstallation(change("remove", "A", 3))).rejects.toThrow("ConversationVersionUnavailable");
    expect(write).toHaveBeenCalledTimes(1);
  });

  it("bounds conditional collisions and never falls back to an unconditional write", async () => {
    const { state, repository } = conversationFixture();
    await repository().applyInstallation(change("add", "A", 1));
    const write = vi.spyOn(state, "updateEntity").mockRejectedValue(tableError(412));
    const read = vi.spyOn(state, "getEntity");
    await expect(repository().applyInstallation(change("add", "B", 2))).rejects.toThrow("ConversationVersionConflict");
    expect(write).toHaveBeenCalledTimes(3);
    expect(read).toHaveBeenCalledTimes(3);
    expect(state.version).toBe(1);
  });

  it("preserves incomplete legacy rows and malformed installation state for review", async () => {
    const { state, repository } = conversationFixture();
    for (const value of [
      { conversation: { id: "A", tenantId: tenant }, user: {} },
      { tenantId: tenant, latestAt: "invalid" },
      { tenantId: tenant, latestAt: change("add", "A", 1).at, active: {} }
    ]) {
      state.rows.set(owner, {
        partitionKey: "conversation", rowKey: owner, value: JSON.stringify(value),
        timestamp: "2026-01-01T00:00:01Z", etag: '"old"'
      });
      await repository().applyInstallation(change("add", "B", 3));
      await repository().applyInstallation(change("remove", "A", 4));
      expect(await repository().getConversation(owner)).toBeUndefined();
      expect(state.version).toBe(0);
    }
  });

  it("requires a newer scoped installation for a legacy reference", async () => {
    const { state, repository } = conversationFixture();
    const legacy = change("add", "A", 1);
    if (legacy.action !== "add") throw new Error("unexpected fixture");
    state.rows.set(owner, {
      partitionKey: "conversation", rowKey: owner, value: JSON.stringify(legacy.reference),
      timestamp: "2026-01-01T00:00:03.0000000Z", etag: '"legacy"'
    });
    await repository().applyInstallation(change("add", "A", 2));
    await repository().applyInstallation(change("add", "B", 4, owner, "foreign"));
    expect(await repository().getConversation(owner)).toBeUndefined();
    expect(state.version).toBe(0);
    await repository().applyInstallation(change("add", "B", 4));
    expect(await repository().getConversation(owner)).toMatchObject({ conversation: { id: "B" } });
  });
});
