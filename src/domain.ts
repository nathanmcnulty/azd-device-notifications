export type EventType = "deviceRegistered" | "deviceEnrolled" | "deviceNoncompliant";
export type Severity = "low" | "medium" | "high";
export type Audience = "user" | "admin";
export type Transport = "teamsDm" | "teamsWebhook" | "email";

export interface DeviceEvent {
  id: string;
  type: EventType;
  occurredAt: string;
  severity: Severity;
  correlationId?: string;
  synthetic?: boolean;
  device: {
    id?: string;
    azureADDeviceId?: string;
    displayName?: string;
    operatingSystem?: string;
    ownership?: string;
  };
  actor?: { id?: string; displayName?: string; upn?: string };
  owner?: { id?: string; displayName?: string; upn?: string; email?: string };
  previousComplianceState?: string;
  complianceState?: string;
  gracePeriodExpirationDateTime?: string;
}

export interface ManagedDevice {
  id: string;
  azureADDeviceId?: string;
  deviceName?: string;
  enrolledDateTime?: string;
  complianceState?: string;
  complianceGracePeriodExpirationDateTime?: string;
  lastSyncDateTime?: string;
  operatingSystem?: string;
  managedDeviceOwnerType?: string;
  userId?: string;
  userPrincipalName?: string;
  emailAddress?: string;
  userDisplayName?: string;
}

export interface DeviceSnapshot {
  deviceId: string;
  firstSeenAt: string;
  enrolledDateTime?: string;
  complianceState: string;
  complianceGracePeriodExpirationDateTime?: string;
  lastSyncDateTime?: string;
}

export interface WatermarkRepository {
  get(name: string): Promise<string | undefined>;
  set(name: string, value: string): Promise<void>;
}

export interface SnapshotRepository {
  getSnapshot(deviceId: string): Promise<DeviceSnapshot | undefined>;
  put(snapshot: DeviceSnapshot): Promise<void>;
}

export type InstallationChange = {
  ownerObjectId: string;
  tenantId: string;
  conversationId: string;
  at: string;
} & (
  | { action: "remove" }
  | {
      action: "add";
      reference: {
        channelId: "msteams";
        serviceUrl: string;
        bot: { id: string; role: "bot" };
        user: { id: string; aadObjectId: string };
        conversation: { id: string; isGroup: false; conversationType: "personal"; tenantId: string };
      };
    }
);

export interface ConversationRepository {
  getConversation(ownerObjectId: string): Promise<unknown | undefined>;
  applyInstallation(change: InstallationChange): Promise<void>;
}

export class PermanentDeliveryError extends Error {}

export class ProviderRequestError extends Error {
  constructor(
    provider: ProviderRequestError["provider"],
    code: string,
    statusCode?: number,
    operationId?: string
  ) {
    const safeCode = /^[A-Za-z][A-Za-z0-9._-]{0,127}$/.test(code) ? code : "ProviderFailure";
    super(safeCode);
    this.provider = provider;
    this.name = "ProviderRequestError";
    this.code = safeCode;
    this.statusCode = typeof statusCode === "number" && Number.isInteger(statusCode) && statusCode >= 100 && statusCode <= 599
      ? statusCode
      : undefined;
    this.operationId = operationId && /^[A-Za-z0-9][A-Za-z0-9._:|-]{0,511}$/.test(operationId)
      ? operationId
      : undefined;
  }

  readonly provider: "microsoftGraph" | "teamsWorkflow";
  readonly code: string;
  readonly statusCode?: number;
  readonly operationId?: string;
}

export interface OutboxRepository {
  reserve(fingerprint: string, event: DeviceEvent): Promise<"reserved" | "published" | "pending">;
  release(fingerprint: string): Promise<void>;
  enqueue(event: DeviceEvent): Promise<void>;
}

export type DeliveryReservation =
  | { status: "reserved"; etag: string }
  | { status: "delivered" }
  | { status: "pending" }
  | { status: "reviewRequired" };

export interface NotificationHistoryRepository {
  reserveDelivery(key: string, legacyDeliveredKey?: string): Promise<DeliveryReservation>;
  markDeliveryStarted(key: string, etag: string): Promise<string>;
  releaseDelivery(key: string, etag: string): Promise<void>;
  completeDelivery(key: string, etag: string, sentAt: string): Promise<void>;
}

export interface Logger {
  info(message: string, properties?: Record<string, unknown>): void;
  warn(message: string, properties?: Record<string, unknown>): void;
  error(message: string, properties?: Record<string, unknown>): void;
}
