import type { InstallationChange } from "../src/domain.js";
import { AzureStateRepository } from "../src/repositories.js";

export const owner = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
export const tenant = "11111111-1111-4111-8111-111111111111";

export function change(action: "add" | "remove", conversationId: string, second: number,
  ownerObjectId = owner, tenantId = tenant): InstallationChange {
  const at = new Date(Date.UTC(2026, 0, 1, 0, 0, second)).toISOString().replace(".000Z", ".000000000Z");
  const scope = { ownerObjectId, tenantId, conversationId, at };
  if (action === "remove") return { ...scope, action };
  return {
    ...scope, action,
    reference: {
      channelId: "msteams", serviceUrl: "fixture-transport",
      bot: { id: "fixture-bot-" + conversationId, role: "bot" },
      user: { id: "fixture-user", aadObjectId: ownerObjectId },
      conversation: { id: conversationId, tenantId, isGroup: false, conversationType: "personal" }
    }
  };
}

interface Row {
  partitionKey: string;
  rowKey: string;
  value?: string;
  status?: string;
  etag?: string;
  timestamp?: string;
}

export function tableError(statusCode: number) {
  return Object.assign(new Error("fixture table error"), { statusCode });
}

function table(partition: string, mode: string) {
  const rows = new Map<string, Row>();
  let version = 0;
  function requirePartition(key: string) {
    if (key !== partition) throw new Error("Unexpected partition");
  }
  function write(row: Row) {
    requirePartition(row.partitionKey);
    const etag = '"' + ++version + '"';
    rows.set(row.rowKey, { ...row, etag });
    return { etag };
  }
  return {
    rows,
    get version() { return version; },
    async getEntity(partitionKey: string, key: string) {
      requirePartition(partitionKey);
      const row = rows.get(key);
      if (!row) throw tableError(404);
      return { ...row };
    },
    async createEntity(row: Row) {
      if (rows.has(row.rowKey)) throw tableError(409);
      return write(row);
    },
    async updateEntity(row: Row, updateMode: string, options: { etag: string }) {
      if (updateMode !== mode || !options.etag || options.etag === "*") throw new Error("Unsafe write");
      const current = rows.get(row.rowKey);
      if (current?.etag !== options.etag) throw tableError(412);
      return write(mode === "Merge" ? { ...current, ...row } : row);
    }
  };
}

export function conversationFixture() {
  const state = table("conversation", "Replace");
  const history = table("notification", "Merge");
  function repository() {
    const repo = Object.create(AzureStateRepository.prototype) as AzureStateRepository;
    Object.assign(repo, { ready: Promise.resolve(), state, history });
    return repo;
  }
  return { state, history, repository };
}
