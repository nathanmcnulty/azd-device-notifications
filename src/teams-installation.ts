import type { InstallationChange } from "./domain.js";

// Compare UTC instants at the precision supplied by Teams. Date.parse alone
// rounds sub-millisecond events together and normalizes invalid calendar dates.
export function installationTime(value: unknown): string | undefined {
  if (value instanceof Date && Number.isFinite(value.getTime())) value = value.toISOString();
  if (typeof value !== "string") return undefined;
  const match = /^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.(\d{1,9}))?(?:Z|\+00:00)$/.exec(value);
  if (!match) return undefined;
  const seconds = match[1] + ".000Z";
  const date = new Date(seconds);
  if (!Number.isFinite(date.getTime()) || date.toISOString() !== seconds) return undefined;
  return match[1] + "." + (match[2] ?? "").padEnd(9, "0") + "Z";
}

interface StoredReference {
  user: { aadObjectId: string };
  conversation: { id: string; tenantId: string };
}

interface InstallationState {
  tenantId: string;
  latestAt: string;
  active?: { at: string; reference: StoredReference };
}

function matchesOwner(reference: StoredReference | undefined, owner: string, tenant: string) {
  return reference?.user?.aadObjectId === owner &&
    reference.conversation?.tenantId === tenant &&
    typeof reference.conversation.id === "string" && reference.conversation.id.trim() !== "";
}

export function readInstallation(value: string, owner: string): InstallationState | undefined {
  const state = JSON.parse(value) as InstallationState | null;
  if (!state || typeof state.tenantId !== "string" || !state.latestAt ||
    installationTime(state.latestAt) !== state.latestAt) return undefined;
  if (state.active !== undefined && (
    !state.active?.at || installationTime(state.active.at) !== state.active.at ||
    state.active.at > state.latestAt || !matchesOwner(state.active.reference, owner, state.tenantId)
  )) return undefined;
  return state;
}

export function nextInstallation(
  row: { value: string; timestamp?: string } | undefined,
  change: InstallationChange
): InstallationState | undefined {
  const { ownerObjectId, tenantId, conversationId, at } = change;
  if (!at || installationTime(at) !== at) return undefined;
  let current: InstallationState | undefined;
  if (row) {
    current = readInstallation(row.value, ownerObjectId);
    if (!current) {
      // A legacy row is never delivery evidence. Only a newer scoped event
      // can supersede it, using the table's last write as a lower bound.
      const legacy = JSON.parse(row.value) as StoredReference | null;
      const written = installationTime(row.timestamp);
      if (!legacy || typeof legacy !== "object" || "latestAt" in legacy || "active" in legacy ||
        !written || at <= written ||
        !matchesOwner(legacy, ownerObjectId, tenantId) ||
        (change.action === "remove" && legacy.conversation.id !== conversationId)) return undefined;
    } else if (current.tenantId !== tenantId) return undefined;
  }

  if (change.action === "add") {
    if (!matchesOwner(change.reference, ownerObjectId, tenantId) ||
      change.reference.conversation.id !== conversationId) return undefined;

    // Compare with the active add before checking the watermark. A later
    // removal for another conversation may have advanced only the latter.
    if (current?.active?.at === at) {
      if (current.active.reference.conversation.id === conversationId) return undefined;
      // Neither simultaneous add proves which route is current. Retain
      // only the watermark so neither can restore routing by redelivery.
      return { tenantId, latestAt: current.latestAt };
    }
    if (current && at <= current.latestAt) return undefined;
    return { tenantId, latestAt: at, active: { at, reference: change.reference } };
  }

  // Remember removals even when the add hasn't arrived. A different
  // conversation may advance the watermark but cannot revoke this one.
  const active = current?.active;
  if (current && active && active.reference.conversation.id === conversationId && at >= active.at) {
    return { tenantId, latestAt: current.latestAt > at ? current.latestAt : at };
  }
  if (current && at <= current.latestAt) return undefined;
  return { tenantId, latestAt: at, active };
}
