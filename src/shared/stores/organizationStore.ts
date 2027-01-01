// src/shared/stores/organizationStore.ts
// @see src/tests/stores/organizationStore.spec.ts - Test fixtures for Organization schema

import {
  type UpdateDefaultOrganizationRequest,
  updateDefaultOrganizationRequestSchema,
} from '@/schemas/api/account/requests/update-default-organization';
import {
  type UpdateDefaultOrganizationResponse,
  updateDefaultOrganizationResponseSchema,
} from '@/schemas/api/account/responses/default-organization';
import {
  organizationResponseSchema,
  organizationsResponseSchema,
} from '@/schemas/api/organizations';
import { updateSharingPolicyRequestSchema } from '@/schemas/api/organizations/requests/update-sharing-policy';
import type { SharingPolicy } from '@/schemas/contracts/sharing-policy';
import { loggingService } from '@/services/logging.service';
import { useApi } from '@/shared/composables/useApi';
import { useUnsavedInputGuard } from '@/shared/composables/useUnsavedInputGuard';
import type {
  CreateInvitationPayload,
  CreateOrganizationPayload,
  Organization,
  OrganizationInvitation,
  UpdateOrganizationPayload,
} from '@/types/organization';
import {
  createInvitationPayloadSchema,
  createOrganizationPayloadSchema,
  organizationInvitationSchema,
  updateOrganizationPayloadSchema,
} from '@/types/organization';
import { gracefulParse } from '@/utils/schemaValidation';
import { createEventHook } from '@vueuse/core';
import { CanceledError, isAxiosError, isCancel } from 'axios';
import { defineStore } from 'pinia';
import { computed, ref, shallowReactive, shallowRef, watch } from 'vue';
import { z } from 'zod';

import { useAuthStore } from './authStore';
import { useBootstrapStore } from './bootstrapStore';

/**
 * sessionStorage key for a selection whose server write has not been answered
 * yet. It is not a copy of the current selection: it exists only between
 * sending the write and the server's reply, so that a page load which
 * overtakes the write can send it again (resumePendingSelection). The server
 * session stays the one authority for the selection across page loads.
 *
 * The value is `{ objid, at, custid }`: the organization, when the user chose
 * it, and the account that chose it. `at` is never moved forward by a later
 * attempt. A note older than PENDING_ORG_SELECTION_MAX_AGE_MS is never sent
 * again: the reload it exists for follows the selection within seconds. A
 * note left by another account is never sent either.
 */
export const PENDING_ORG_SELECTION_KEY = 'pendingOrganizationSelection';
export const PENDING_ORG_SELECTION_MAX_AGE_MS = 60_000;

interface PendingSelectionNote {
  objid: string;
  at: number;
  custid: string;
}

function readPendingNote(): PendingSelectionNote | null {
  try {
    const raw = sessionStorage.getItem(PENDING_ORG_SELECTION_KEY);
    if (!raw) return null;
    const note = JSON.parse(raw) as Partial<PendingSelectionNote> | null;
    if (
      typeof note?.objid === 'string' &&
      typeof note.at === 'number' &&
      typeof note.custid === 'string'
    ) {
      return { objid: note.objid, at: note.at, custid: note.custid };
    }
  } catch {
    // Unavailable storage or an unreadable value: the same as no note.
  }
  return null;
}

/**
 * Note `objid` as chosen now by `custid`, or drop the note (null). Nothing is
 * noted without an account to name: it could not be told whose selection it
 * was after a page load.
 */
function writePendingSelection(objid: string | null, custid = ''): void {
  try {
    if (objid && custid) {
      const note: PendingSelectionNote = { objid, at: Date.now(), custid };
      sessionStorage.setItem(PENDING_ORG_SELECTION_KEY, JSON.stringify(note));
    } else {
      sessionStorage.removeItem(PENDING_ORG_SELECTION_KEY);
    }
  } catch {
    // Storage unavailable: the write goes out as usual, it just cannot be
    // sent again after a page load.
  }
}

/** How the server answered a selection write, if it did. */
type SelectionReply = 'accepted' | 'refused' | 'unanswered';

// The API client has no default deadline. A lost reply must not block later saves indefinitely.
const ORGANIZATION_UPDATE_TIMEOUT_MS = 10_000;

const DEFAULT_CHANGE_FAILED = 'Unable to update the default organization. Please try again.';

function defaultChangeRefused(error: unknown): boolean {
  const status = isAxiosError(error) ? error.response?.status : undefined;
  return status !== undefined && status >= 400 && status < 500 && status !== 408;
}

export type InvitationChange = { action: 'send' } | { action: 'resend' | 'revoke'; id: string };

/* eslint-disable max-lines-per-function */
export const useOrganizationStore = defineStore('organization', () => {
  const $api = useApi();

  // State
  const organizations = ref<Organization[]>([]);
  const currentOrganization = ref<Organization | null>(null);
  // A remounted editor needs the result of a previous visit's save.
  // Selecting an organization or loading the list does not confirm an edit.
  const lastSettingsSave = shallowRef<Organization | null>(null);
  // Both the save and the check failed. Keep the last list for navigation,
  // but don't use its default flag to prevent an explicit retry.
  const defaultUnconfirmed = ref(false);
  const currentOrganizationId = computed(() => currentOrganization.value?.objid);
  const invitations = ref<OrganizationInvitation[]>([]);
  // A write can outlive the Members page. Share only its lock and outcome,
  // never the old page's permissions, addresses or draft.
  const pendingInvitationActions = shallowReactive(new Map<string, symbol>());
  const invitationFinished = createEventHook<{
    target: string;
    change: InvitationChange;
    outcome: 'success' | 'error' | 'forbidden';
  }>();
  const _initialized = ref(false);
  // Only a validated full list advances this, never a local change to the default.
  const listRevision = ref(0);
  const loading = ref(false);
  type PlanFields = Pick<Organization, 'planid' | 'limits'>;
  type ConfirmedRecord = {
    updated: number;
    name: string;
    plan: PlanFields;
    preferNameOnTie: boolean;
    preferPlanOnTie: boolean;
  };
  type SharingFields = Pick<Organization, 'sharing_policy' | 'sharing_policy_invalid'>;
  // Confirmations apply only to the list request in flight when they arrive.
  type PendingList = {
    controller: AbortController;
    records: Map<string, ConfirmedRecord>;
    sharing: Map<string, SharingFields>;
  };
  const pendingList = shallowRef<PendingList | null>(null);
  type PendingDetail = { extid: string; sharing?: SharingFields };
  const pendingDetails = new Set<PendingDetail>();

  // Getters
  const hasOrganizations = computed(() => organizations.value.length > 0);

  const hasNonDefaultOrganizations = computed(() =>
    organizations.value.some((org) => !org.is_default)
  );

  const getOrganizationById = computed(
    () =>
      (orgId: string): Organization | undefined =>
        organizations.value.find((o) => o.objid === orgId)
  );

  /**
   * Lookup by external (route-visible) id. Mirrors `getOrganizationById` but
   * uses the `extid` field that route params and the auth-result envelope
   * carry. Returns `undefined` when the list hasn't loaded the org yet —
   * callers that want to fall back to the active org compose that themselves
   * (e.g. `getOrganizationByExtid(extid) ?? currentOrganization`).
   */
  const getOrganizationByExtid = computed(
    () =>
      (extid: string): Organization | undefined =>
        organizations.value.find((o) => o.extid === extid)
  );

  /**
   * The organization to fall back to when nothing is selected: this user's
   * default org, then the first in the list. Null until the list has an
   * entry. Reads `is_current_user_default`, not `is_default`: a member of
   * someone else's default workspace sees that org flagged `is_default` too.
   */
  const defaultOrganization = computed(
    (): Organization | null =>
      organizations.value.find((o) => o.is_current_user_default) ?? organizations.value[0] ?? null
  );

  const isInitialized = computed(() => _initialized.value);
  const isListFetched = computed(() => listRevision.value > 0);
  const isListLoading = computed(() => pendingList.value !== null);

  // Actions

  /**
   * Initialize the store
   */
  function init() {
    if (_initialized.value) return { hasOrganizations, isInitialized };

    _initialized.value = true;
    return { hasOrganizations, isInitialized };
  }

  /**
   * Abort ongoing list fetch request
   */
  function abort() {
    pendingList.value?.controller.abort();
    pendingList.value = null;
  }

  // Timestamps have second precision. On a tie, a detail read begun after
  // the list confirms both fields. A rename alone confirms only the name.
  function confirmRecord(org: Organization, source: 'detail' | 'earlierDetail' | UpdateKind) {
    const records = pendingList.value?.records;
    if (!records) return;
    const updated = org.updated.getTime();
    const prior = records.get(org.objid);
    if (prior && prior.updated > updated) return;
    const next: ConfirmedRecord = {
      updated,
      name: org.display_name,
      plan: org,
      preferNameOnTie: source === 'detail' || source === 'general',
      preferPlanOnTie: source === 'detail',
    };
    if (prior?.updated === updated) {
      if (prior.preferPlanOnTie && source === 'earlierDetail') return;
      if (prior.preferNameOnTie && !next.preferNameOnTie) {
        next.name = prior.name;
        next.preferNameOnTie = true;
      }
      next.preferPlanOnTie ||= prior.preferPlanOnTie;
    }
    records.set(org.objid, next);
  }

  function sharingFields(org: Organization): SharingFields {
    return {
      sharing_policy: org.sharing_policy,
      sharing_policy_invalid: org.sharing_policy_invalid,
    };
  }

  // Sharing is saved independently of the workspace name and its timestamp.
  // A sharing save or a detail read begun after the list can supersede it.
  function confirmSharing(org: Organization, saved = false) {
    if (!org.sharing_policy) return;
    const fields = sharingFields(org);
    pendingList.value?.sharing.set(org.objid, fields);
    // A detail read already in flight can also predate an explicit Sharing save.
    if (saved) {
      for (const detail of pendingDetails) {
        if (detail.extid === org.extid) detail.sharing = fields;
      }
    }
  }

  // The list can omit individual limits. Only refresh the lifetime used by
  // the composer, leaving unrelated details on the destination intact.
  function planFields(source: PlanFields, target: Organization) {
    const lifetime = source.limits?.secret_lifetime;
    return {
      planid: source.planid,
      ...(lifetime !== undefined && { limits: { ...target.limits, secret_lifetime: lifetime } }),
    };
  }

  function refreshSelection(current: Organization, org: Organization) {
    const lifetime = org.limits?.secret_lifetime;
    const lifetimeChanged = lifetime !== undefined && lifetime !== current.limits?.secret_lifetime;
    if (
      current.display_name === org.display_name && current.planid === org.planid &&
      !org.sharing_policy && !lifetimeChanged
    ) return;

    currentOrganization.value = {
      ...current,
      display_name: org.display_name,
      ...(org.sharing_policy && sharingFields(org)),
      ...planFields(org, current),
    };
  }

  function applyConfirmation(org: Organization, confirmed: ConfirmedRecord) {
    const updated = org.updated.getTime();
    if (confirmed.updated < updated) return;
    if (confirmed.updated > updated || confirmed.preferNameOnTie) {
      org.display_name = confirmed.name;
    }
    if (confirmed.updated > updated || confirmed.preferPlanOnTie) {
      Object.assign(org, planFields(confirmed.plan, org));
    }
  }

  function refreshRecords(records: Organization[], list: PendingList, read: number) {
    const current = currentOrganization.value;
    for (const org of records) {
      const confirmed = list.records.get(org.objid);
      if (confirmed) applyConfirmation(org, confirmed);
      const sharing = list.sharing.get(org.objid);
      if (sharing) Object.assign(org, sharing);

      // A newer detail can supply the plan without changing the list timestamp.
      rememberRefresh(org, read, confirmed?.updated);
      if (current?.objid === org.objid) refreshSelection(current, org);
    }
  }

  /**
   * Fetch all organizations for the current user.
   *
   * Throws when the response fails schema validation instead of returning an
   * empty list. Consumers that fail closed (route guards deciding whether the
   * user holds a role in any org) must be able to distinguish a failed lookup
   * from a confirmed empty list; swallowing the parse failure made a malformed
   * response indistinguishable from "owns no org" and surfaced as a role
   * refusal. On a throw the store is left exactly as a network rejection
   * leaves it: `organizations` untouched and `isListFetched` not set.
   */
  async function fetchOrganizations(timeout?: number): Promise<Organization[]> {
    abort(); // Cancel any previous list fetch (deduplication)
    const controller = new AbortController();
    const list: PendingList = { controller, records: new Map(), sharing: new Map() };
    pendingList.value = list;
    loading.value = true;

    try {
      const read = ++readSequence;
      const response = await $api.get('/api/organizations', {
        signal: controller.signal,
        timeout,
      });

      const result = gracefulParse(organizationsResponseSchema, response.data, 'OrganizationsResponse');
      if (!result.ok) {
        throw new Error('Unable to load organizations. Please try again.');
      }
      refreshRecords(result.data.records, list, read);
      organizations.value = result.data.records;
      defaultUnconfirmed.value = false;
      listRevision.value += 1;
      resumePendingSelection();
      return organizations.value;
    } finally {
      loading.value = false;
      if (pendingList.value?.controller === controller) pendingList.value = null;
    }
  }

  /**
   * Fetch a single organization by external ID (extid)
   *
   * @param extid - The external ID for API calls (e.g., "on1234abc")
   */
  async function fetchOrganization(
    extid: string,
    isCurrent: () => boolean = () => true
  ): Promise<Organization> {
    // No abort() call here - single-org fetches are fast and shouldn't
    // cancel in-flight list fetches (which would break the org dropdown)
    const list = pendingList.value;
    const detail: PendingDetail = { extid };
    pendingDetails.add(detail);
    loading.value = true;

    try {
      const read = ++readSequence;
      const response = await $api.get(`/api/organizations/${extid}`);

      const result = gracefulParse(organizationResponseSchema, response.data, 'OrganizationResponse');
      if (!result.ok) {
        throw new Error('Unable to load organization. Please try again.');
      }
      // A settings view may have been replaced while its detail request was pending.
      if (!isCurrent()) return result.data.record;
      if (detail.sharing && result.data.record.extid === extid) {
        Object.assign(result.data.record, detail.sharing);
      }
      const afterList = list === pendingList.value;
      confirmRecord(result.data.record, afterList ? 'detail' : 'earlierDetail');
      if (afterList) confirmSharing(result.data.record);
      rememberRefresh(result.data.record, read);
      currentOrganization.value = result.data.record;

      // Update in organizations array if exists (use returned objid for matching)
      const index = organizations.value.findIndex((o) => o.objid === result.data.record.objid);
      if (index !== -1) {
        organizations.value[index] = result.data.record;
      } else {
        organizations.value.push(result.data.record);
      }

      return result.data.record;
    } finally {
      pendingDetails.delete(detail);
      loading.value = false;
    }
  }

  /**
   * Create a new organization
   */
  async function createOrganization(
    payload: CreateOrganizationPayload,
    shouldSelect: () => boolean = () => true
  ): Promise<Organization> {
    loading.value = true;

    try {
      const payloadResult = gracefulParse(createOrganizationPayloadSchema, payload, 'CreateOrganizationPayload');
      if (!payloadResult.ok) {
        throw new Error('Invalid organization data.');
      }

      const response = await $api.post('/api/organizations', payloadResult.data);

      const orgResult = gracefulParse(organizationResponseSchema, response.data, 'OrganizationResponse');
      if (!orgResult.ok) {
        throw new Error('Unable to create organization. Please try again.');
      }
      // A directory refresh may already have picked up the first POST.
      if (!organizations.value.some((org) => org.objid === orgResult.data.record.objid)) {
        organizations.value.push(orgResult.data.record);
      }
      // Keep the new workspace listed even if Back has already started.
      if (shouldSelect()) await selectOrganization(orgResult.data.record);

      return orgResult.data.record;
    } finally {
      loading.value = false;
    }
  }

  /**
   * Update an organization
   *
   * @param extid - The external ID for API calls
   */
  async function updateOrganization(
    extid: string,
    payload: UpdateOrganizationPayload
  ): Promise<Organization> {
    const result = gracefulParse(updateOrganizationPayloadSchema, payload, 'UpdateOrganizationPayload');
    if (!result.ok) throw new Error('Invalid organization update data.');
    return putOrganization(extid, result.data);
  }

  async function updateSharingPolicy(
    extid: string,
    policy: SharingPolicy,
    base?: SharingPolicy | null
  ): Promise<Organization> {
    const payload = updateSharingPolicyRequestSchema.parse({
      sharing_policy: policy,
      base_sharing_policy: base,
    });
    return putOrganization(extid, payload);
  }

  // Each form returns a full organization. Carry the confirmed fields of
  // concurrent saves into later replies that may predate those changes.
  type UpdateKind = 'general' | 'sharing' | 'billing';
  interface PendingUpdate {
    extid: string;
    kind: UpdateKind;
    done: Promise<void>;
    confirmed?: Partial<Organization>;
    readsAtSend?: number;
    refreshedPlan?: PlanFields & { updated: number };
  }
  const pendingUpdates = shallowReactive(new Set<PendingUpdate>());
  let readSequence = 0;

  // A Sharing save can outlive its form. Keep the reload warning through
  // the wait for an earlier visit's reply and the subsequent PUT.
  const sharingSaves = computed(() => [...pendingUpdates].filter(update => update.kind === 'sharing'));
  useUnsavedInputGuard(() => sharingSaves.value.length > 0);

  function hasQueuedSharingSave(extid: string): boolean {
    return sharingSaves.value.filter(update => update.extid === extid).length > 1;
  }

  // A rename or billing reply includes a snapshot of unrelated sharing settings.
  // Carry forward only reads started after the PUT went out, even for queued saves.
  function rememberRefresh(org: Organization, read: number, confirmedAt = 0) {
    for (const update of pendingUpdates) {
      if (update.extid !== org.extid) continue;
      if (update.readsAtSend === undefined || read <= update.readsAtSend) continue;
      // A partial list can update the plan ID without repeating its lifetime.
      update.refreshedPlan = {
        updated: Math.max(org.updated.getTime(), confirmedAt),
        planid: org.planid,
        limits: org.limits?.secret_lifetime === undefined
          ? update.refreshedPlan?.limits
          : org.limits,
      };
      if (update.kind !== 'sharing' && org.sharing_policy) {
        update.confirmed = { ...update.confirmed, ...sharingFields(org) };
      }
    }
  }

  function confirmedFields(kind: UpdateKind, record: Organization): Partial<Organization> {
    switch (kind) {
      case 'sharing':
        return sharingFields(record);
      case 'billing':
        return { billing_email: record.billing_email, contact_email: record.contact_email };
      case 'general':
        return { display_name: record.display_name, description: record.description };
    }
  }

  function mergeUpdate(request: PendingUpdate, record: Organization): Organization {
    const updated = { ...record, ...request.confirmed };
    // Plan timestamps can tie within a second. Prefer the later read on a tie.
    const plan = request.refreshedPlan;
    if (plan && plan.updated >= record.updated.getTime()) {
      Object.assign(updated, planFields(plan, updated));
    }
    return updated;
  }

  function applyUpdate(request: PendingUpdate, record: Organization): Organization {
    if (!pendingUpdates.has(request)) return record; // Store reset while awaiting the response.
    for (const other of pendingUpdates) {
      if (other.extid !== request.extid || other.kind === request.kind) continue;
      other.confirmed = { ...other.confirmed, ...confirmedFields(request.kind, record) };
    }

    const updated = mergeUpdate(request, record);
    confirmRecord(updated, request.kind);
    // A rename or billing reply cannot establish a sharing override on its
    // own. Once a detail or sharing save has done so, keep that override in
    // step with the record we apply, including any concurrent sharing save.
    if (request.kind === 'sharing' || pendingList.value?.sharing.has(updated.objid)) {
      confirmSharing(updated, request.kind === 'sharing');
    }
    const index = organizations.value.findIndex((o) => o.objid === updated.objid);
    if (index !== -1) organizations.value[index] = updated;
    if (currentOrganization.value?.objid === updated.objid) {
      currentOrganization.value = updated;
      if (request.kind !== 'billing') lastSettingsSave.value = updated;
    }
    return updated;
  }

  // Switching away and back creates a new editor while a PUT may still
  // be in flight. Wait for the last save from the same settings form.
  function queueUpdate(extid: string, payload: object) {
    let kind: UpdateKind = 'general';
    if ('sharing_policy' in payload) kind = 'sharing';
    else if ('billing_email' in payload) kind = 'billing';
    let previous: Promise<void> | undefined;
    for (const update of pendingUpdates) {
      if (kind !== 'billing' && update.extid === extid && update.kind === kind) {
        previous = update.done;
      }
    }

    let finish!: () => void;
    const done = new Promise<void>((resolve) => { finish = resolve; });
    const request: PendingUpdate = { extid, kind, done };
    pendingUpdates.add(request);
    return { request, previous, finish };
  }

  async function sendUpdate(request: PendingUpdate, payload: object): Promise<Organization> {
    const suffix = request.kind === 'sharing' ? '/sharing-policy' : '';
    const path = `/api/organizations/${request.extid}${suffix}`;
    // Billing can wait for Stripe after the local save. Keep its normal client timeout.
    const config = request.kind === 'billing'
      ? undefined
      : { timeout: ORGANIZATION_UPDATE_TIMEOUT_MS };
    request.readsAtSend = readSequence;
    const response = await $api.put(path, payload, config);
    const result = gracefulParse(organizationResponseSchema, response.data, 'OrganizationResponse');
    if (!result.ok || result.data.record.extid !== request.extid) {
      throw new Error('Unable to update organization. Please try again.');
    }

    return applyUpdate(request, result.data.record);
  }

  async function putOrganization(extid: string, payload: object): Promise<Organization> {
    const { request, previous, finish } = queueUpdate(extid, payload);
    loading.value = true;

    try {
      if (previous) {
        const account = bootstrap.custid;
        await previous;
        if (
          !pendingUpdates.has(request) ||
          account !== bootstrap.custid ||
          !useAuthStore().protectedActionsAvailable
        ) {
          throw new CanceledError();
        }
        // Only carry over changes that overlap the PUT itself.
        request.confirmed = undefined;
      }
      return await sendUpdate(request, payload);
    } finally {
      if (pendingUpdates.delete(request)) loading.value = pendingUpdates.size > 0;
      finish();
    }
  }

  /**
   * Delete an organization
   *
   * @param extid - The external ID for API calls
   */
  async function deleteOrganization(extid: string): Promise<void> {
    loading.value = true;

    try {
      // Find the org before deleting to get internal ID for cleanup
      const orgToDelete = organizations.value.find((o) => o.extid === extid);
      await $api.delete(`/api/organizations/${extid}`);

      // Remove from organizations array using internal objid (always present)
      if (orgToDelete) {
        organizations.value = organizations.value.filter((o) => o.objid !== orgToDelete.objid);

        if (lastSettingsSave.value?.objid === orgToDelete.objid) lastSettingsSave.value = null;

        // Clear currentOrganization if it's the deleted organization
        if (currentOrganization.value?.objid === orgToDelete.objid) {
          currentOrganization.value = null;
        }
      }
    } finally {
      loading.value = false;
    }
  }

  /**
   * Set the current organization for this tab only. Route-driven and
   * housekeeping callers use this; it does not change what the server will
   * hand back on the next page load. A user's explicit choice goes through
   * selectOrganization.
   */
  function setCurrentOrganization(org: Organization | null) {
    currentOrganization.value = org;
  }

  // A Settings route is a newer choice for this tab, even when it names
  // the workspace already shown. It can open before the first list arrives.
  let settingsExtid: string | undefined;

  function enterOrganizationSettings(extid: string) {
    settingsExtid = extid;
    const cached = getOrganizationByExtid.value(extid);
    if (cached) setCurrentOrganization(cached);
  }

  /**
   * Sync the selected organization to the backend (fire-and-forget). Resolves
   * once this selection has been sent, or skipped because a later one
   * replaced it while it waited.
   *
   * Page loads carry no O-Organization-ID header, so the bootstrap payload can
   * only name the selected org if the server session remembers it. Sends the
   * same identifier the axios request interceptor puts in that header (objid).
   *
   * The POST is a protected action (ADR-046#authority-action-gating), gated the
   * same way as syncDomainContextToServer: the local selection still changes;
   * only the server write is withheld.
   */
  async function syncOrganizationContextToServer(org: Organization): Promise<void> {
    if (!org.objid) return;
    if (!useAuthStore().protectedActionsAvailable) {
      // Nothing is sent, so there is nothing to send again after a page load,
      // and an older selection still waiting its turn is no longer the newest.
      writePendingSelection(null);
      queuedSelection = null;
      return;
    }
    writePendingSelection(org.objid, useBootstrapStore().custid);
    if (syncInFlight) {
      // Wait for the reply, then send only the newest selection made since.
      queuedSelection = { org, ticket: writesJoined };
      return syncInFlight;
    }
    return joinChain((ticket) => postOrganizationContexts(org, ticket));
  }

  // Selections are written one at a time, in the order they were made: the
  // server keeps whichever write lands last, and two requests in flight at
  // once can land in either order. While a write is in flight, later
  // selections replace each other in `queuedSelection`; only the newest is
  // sent once the reply arrives. A default change (setDefaultOrganization)
  // takes its turn in the same chain, since the server selects that org too:
  // a selection queued before it goes out before it, one made after it goes
  // out after it. $reset bumps the generation so a chain that outlives it
  // (logout, in-place account change) sends nothing more.
  //
  // The newest selection is also noted in sessionStorage until the server
  // answers it (PENDING_ORG_SELECTION_KEY). An answer of any status settles
  // it; a request that got no answer (network failure, or the page unloading
  // mid-request) leaves the note for resumePendingSelection, which
  // fetchOrganizations runs when the list first loads. A selection sent
  // again takes its turn in the same chain, so one made after the page load
  // goes out after it.
  let syncInFlight: Promise<void> | null = null;
  // `ticket` names the write that was the end of the chain when it was
  // queued; that write sends it (takeQueuedSelection).
  let queuedSelection: { org: Organization; ticket: number } | null = null;
  let syncGeneration = 0;
  // Numbers the writes that joined the chain; the highest is its end.
  let writesJoined = 0;
  let pendingSelectionResumed = false;

  // A retry predates all edits on this page. A default save should only
  // yield to edits made since that save started, including during the POST.
  let draftEdits = 0;

  function noteDraftEdit() {
    draftEdits += 1;
  }

  // Counts selectOrganization calls, so a selection sent again can tell
  // whether the user has chosen since.
  let selectionsMade = 0;
  // Each accepted change gets a distinct reference, even for the same id.
  // A queued save can tell our own earlier change from another tab's.
  type DefaultChange = { objid: string } | null;
  let lastDefaultChange: DefaultChange = null;

  function settlePendingSelection(objid: string): void {
    // A later selection has replaced the note; that one is still unanswered.
    if (readPendingNote()?.objid === objid) writePendingSelection(null);
  }

  /**
   * Send one selection. `ageMs` marks it as one sent again after a page load
   * and says how long ago the user made it; the server refuses it when the
   * session holds a different selection made since.
   */
  async function postOrganizationContext(
    org: Organization,
    ageMs?: number
  ): Promise<SelectionReply> {
    try {
      await $api.post(
        '/api/account/update-organization-context',
        ageMs === undefined
          ? { organization_id: org.objid }
          : { organization_id: org.objid, selection_age_ms: ageMs }
      );
      return 'accepted';
    } catch (error) {
      console.warn('[organizationStore] Failed to sync to server:', error);
      // A request the server never answered rejects with no `response`.
      const answered = (error as { response?: unknown } | null)?.response !== undefined;
      return answered ? 'refused' : 'unanswered';
    }
  }

  /**
   * Send again a selection made at `at`, before this page load. The tab
   * moves to it only once the server has accepted it, and only if nothing
   * else moved the tab while the request was on its way.
   */
  async function resendOrganizationContext(org: Organization, at: number): Promise<SelectionReply> {
    const generation = syncGeneration;
    const selections = selectionsMade;
    const shown = currentOrganizationId.value;
    const reply = await postOrganizationContext(org, Math.max(0, Date.now() - at));
    const untouched =
      generation === syncGeneration &&
      // A matching retry can supply a Members route that skipped the detail read.
      (settingsExtid === undefined || settingsExtid === org.extid) &&
      selections === selectionsMade &&
      currentOrganizationId.value === shown;
    const wouldMoveDraft = draftEdits > 0 && shown !== undefined && shown !== org.objid;
    if (reply === 'accepted' && untouched && !wouldMoveDraft) {
      // The list record may have been updated or removed during the retry.
      const latest = getOrganizationById.value(org.objid);
      if (latest) currentOrganization.value = latest;
    }
    return reply;
  }

  /**
   * Add a write to the end of the chain and return it. `send` starts once the
   * write before it has finished, and gets this write's ticket: selections
   * made from now on are queued under it. A link never rejects, even when
   * `send` throws, so the writes behind it always get their turn.
   */
  function joinChain(send: (ticket: number) => Promise<void>): Promise<void> {
    const prior = syncInFlight;
    writesJoined += 1;
    const ticket = writesJoined;
    syncInFlight = (async () => {
      try {
        if (prior) await prior;
        await send(ticket);
      } catch (error) {
        // A fault, not a reply: senders handle every reply themselves.
        console.warn('[organizationStore] Organization write failed:', error);
      } finally {
        if (ticket === writesJoined) syncInFlight = null;
      }
    })();
    return syncInFlight;
  }

  /**
   * Take the newest selection queued while write `ticket` was the end of
   * the chain, to send next. One queued after a later write joined is left
   * for that write, so it goes out after it.
   */
  function takeQueuedSelection(ticket: number): Organization | null {
    const queued = queuedSelection;
    if (!queued || queued.ticket !== ticket) return null;
    queuedSelection = null;
    if (!useAuthStore().protectedActionsAvailable) {
      // The queued selection is withheld like any other protected write.
      // Drop it here so a later chain does not send it after a newer one.
      writePendingSelection(null);
      return null;
    }
    return queued.org;
  }

  /**
   * Send `first`, then whatever was selected while each write was in flight.
   * `resentFrom` is given when `first` is a selection sent again after a page
   * load: the time the user made it.
   */
  async function postOrganizationContexts(
    first: Organization,
    ticket: number,
    resentFrom?: number
  ): Promise<void> {
    const generation = syncGeneration;
    let next: Organization | null = first;
    let resent = resentFrom;
    while (next) {
      const org = next;
      const reply =
        resent === undefined
          ? await postOrganizationContext(org)
          : await resendOrganizationContext(org, resent);
      resent = undefined;
      if (generation !== syncGeneration) return;
      if (reply !== 'unanswered') settlePendingSelection(org.objid);
      next = takeQueuedSelection(ticket);
    }
  }

  /**
   * Make `org` the current organization as an explicit user choice (the scope
   * switcher) and record it in the server session, which is the one authority
   * for the selection across page loads. A failed sync leaves the in-app
   * selection in place.
   */
  async function selectOrganization(org: Organization): Promise<void> {
    selectionsMade += 1;
    currentOrganization.value = org;
    await syncOrganizationContextToServer(org);
  }

  /**
   * Send again a selection the server never answered, because the page was
   * reloaded or closed while the write was on its way. Without this, a reload
   * made right after a switch can read the session before the write lands and
   * come back on the previous organization.
   *
   * Runs once per page load, when the list first loads (the note holds only
   * an objid; the list supplies the record). The write goes out with its age
   * and the tab stays on the organization the server rendered until the
   * server accepts it (resendOrganizationContext): refused or unanswered,
   * the tab keeps showing what the server holds. The note is left as it is,
   * so its age keeps counting from the user's choice.
   *
   * A note is dropped, not sent, when it is too old, when another account
   * left it, or when it names an organization that is not in the list. While
   * protected actions are unavailable nothing is sent or dropped.
   */
  function resumePendingSelection(): void {
    if (pendingSelectionResumed) return;
    pendingSelectionResumed = true;

    // A write made in this page load is still on its way; the note is its own.
    if (syncInFlight) return;
    if (!useAuthStore().protectedActionsAvailable) return;

    const note = readPendingNote();
    const age = note ? Date.now() - note.at : -1;
    const fresh = age >= 0 && age <= PENDING_ORG_SELECTION_MAX_AGE_MS;
    const own = note?.custid !== '' && note?.custid === useBootstrapStore().custid;
    const org = fresh && own ? organizations.value.find((o) => o.objid === note?.objid) : undefined;
    if (!note || !org) {
      writePendingSelection(null);
      return;
    }
    void joinChain((ticket) => postOrganizationContexts(org, ticket, note.at));
  }

  // Unlike defaultOrganization, this never falls back to the first membership.
  const savedDefaultId = () =>
    organizations.value.find((org) => org.is_current_user_default)?.objid;

  type DefaultReply = UpdateDefaultOrganizationResponse | 'changed' | 'unchecked';
  type DefaultContext = { generation: number; selections: number; edits: number };

  async function sendDefault(
    payload: UpdateDefaultOrganizationRequest,
    generation: number,
    queued: { expected: string | undefined; previous: DefaultChange } | null
  ): Promise<DefaultReply> {
    if (generation !== syncGeneration) throw new CanceledError();
    if (queued) {
      // A different tab may have saved while a switch was in flight. Allow
      // changes made ahead of us in this tab, in the order they were made.
      try {
        await refreshDirectory(ORGANIZATION_UPDATE_TIMEOUT_MS);
      } catch {
        return 'unchecked';
      }
      if (generation !== syncGeneration) throw new CanceledError();
      const expected = queued.previous === lastDefaultChange
        ? queued.expected
        : lastDefaultChange?.objid;
      if (savedDefaultId() !== expected) return 'changed';
    }
    const response = await $api.post('/api/account/update-default-organization', payload);
    const result = gracefulParse(
      updateDefaultOrganizationResponseSchema,
      response.data,
      'UpdateDefaultOrganizationResponse'
    );
    if (!result.ok || result.data.organization_id !== payload.organization_id) {
      throw new Error(DEFAULT_CHANGE_FAILED);
    }
    return result.data;
  }

  // Take a snapshot only if this write has to wait. Later selections must
  // still go out if the default was refused or we decided not to send it.
  function postDefaultOrganization(
    payload: UpdateDefaultOrganizationRequest,
    generation: number
  ): Promise<DefaultReply> {
    const queued = syncInFlight
      ? { expected: savedDefaultId(), previous: lastDefaultChange }
      : null;
    return new Promise((resolve, reject) => {
      void joinChain(async (ticket) => {
        try {
          resolve(await sendDefault(payload, generation, queued));
        } catch (error) {
          reject(error);
        }
        if (generation !== syncGeneration) return;
        const next = takeQueuedSelection(ticket);
        if (next) await postOrganizationContexts(next, ticket);
      });
    });
  }

  function waitForList(deadline?: number): Promise<void> {
    return new Promise((resolve) => {
      let timer: ReturnType<typeof setTimeout> | undefined;
      const stop = watch(isListLoading, () => {
        clearTimeout(timer);
        resolve();
      }, { once: true });
      // A replacement read belongs to another page. Stop waiting for it
      // at the original deadline without cancelling that page's request.
      if (deadline !== undefined) {
        timer = setTimeout(() => {
          stop();
          resolve();
        }, Math.max(0, deadline - performance.now()));
      }
    });
  }

  // A default save started on another page can replace the directory's
  // request. Use its result even if it finished before the cancellation.
  async function refreshDirectory(timeout?: number): Promise<void> {
    const generation = syncGeneration;
    const revision = listRevision.value;
    const deadline = timeout === undefined ? undefined : performance.now() + timeout;
    try {
      await fetchOrganizations(timeout);
    } catch (error) {
      if (!isCancel(error) || generation !== syncGeneration) throw error;
      if (isListLoading.value) await waitForList(deadline);
      if (generation !== syncGeneration || listRevision.value === revision) throw error;
    }
  }

  /** Did a fresh list replace the locally updated flags after this save? */
  async function refreshAfterDefaultChange(
    generation: number,
    change: DefaultChange
  ): Promise<boolean> {
    const localList = organizations.value;
    try {
      await fetchOrganizations();
      return true;
    } catch (error) {
      if (generation !== syncGeneration || lastDefaultChange !== change) return false;
      if (isListLoading.value) {
        // Another page replaced this fetch. Wait for the list it requested
        // before announcing success or selecting the submitted workspace.
        await waitForList();
      } else if (!(error instanceof CanceledError)) {
        console.warn('[organizationStore] Failed to refresh after the default change:', error);
      }
      // A replacement fetch may already have finished. A failed fetch leaves
      // the local array intact, even if an earlier list had loaded.
      return organizations.value !== localList;
    }
  }

  // Saving the account default can finish after the sender starts a
  // draft. Keep that workspace unless a fresh list rules it out.
  function followDefault(next: Organization | null, edits: number, refreshed: boolean) {
    const current = currentOrganization.value;
    if (draftEdits !== edits && current && current.objid !== next?.objid) {
      const listed = getOrganizationById.value(current.objid);
      if (listed || !refreshed) {
        // The switcher reads the active record, which can predate the list.
        current.is_current_user_default = listed?.is_current_user_default ?? false;
        return;
      }
    }
    currentOrganization.value = next;
  }

  // An inconclusive reply doesn't tell us whether the session moved.
  // Only replace an active workspace the fresh list rules out.
  function unavailableDefault(
    org: Organization
  ): UpdateDefaultOrganizationResponse & { unavailable: true } {
    const current = currentOrganizationId.value;
    if (current && !getOrganizationById.value(current)) {
      currentOrganization.value = defaultOrganization.value;
    }
    return { organization_id: org.objid, unavailable: true };
  }

  // A lost reply can follow a successful write. Check the personal flag
  // once, without posting again or treating the list fallback as evidence.
  async function checkDefaultAfterError(
    org: Organization,
    error: unknown,
    { generation, selections, edits }: DefaultContext
  ): Promise<UpdateDefaultOrganizationResponse & { unavailable?: true }> {
    if (generation !== syncGeneration || isCancel(error)) throw new CanceledError();
    if (defaultChangeRefused(error)) throw error;

    const shown = currentOrganizationId.value;
    const change = lastDefaultChange;
    const refreshed = await refreshAfterDefaultChange(generation, change);
    if (generation !== syncGeneration || change !== lastDefaultChange) throw new CanceledError();
    defaultUnconfirmed.value = !refreshed;
    if (!refreshed) throw error;
    const saved = getOrganizationById.value(org.objid);
    if (!saved) return unavailableDefault(org);
    if (!saved.is_current_user_default) throw error;

    lastDefaultChange = { objid: org.objid };
    if (selectionsMade === selections) {
      writePendingSelection(null);
      if (currentOrganizationId.value === shown) followDefault(saved, edits, refreshed);
    }
    return { organization_id: saved.objid };
  }

  /**
   * Make `org` this user's default organization. The server records the
   * default and also selects the org for the current session, so the write
   * takes its turn in the selection chain: after the selections made before
   * it, before those made after it. Until the server accepts it, it changes
   * nothing: refused, earlier selections go out and apply as if it had not
   * been made. Accepted, the tab follows: the default flag moves locally,
   * the list is refetched, and the org becomes current unless a later
   * choice, a new draft or a route change intervened. If the refreshed list
   * excludes the workspace, use the usual fallback and tell the caller.
   * A failed refetch still leaves the accepted change in effect.
   */
  async function setDefaultOrganization(
    org: Organization
  ): Promise<UpdateDefaultOrganizationResponse & { unavailable?: true; changedElsewhere?: true }> {
    const payload = updateDefaultOrganizationRequestSchema.parse({ organization_id: org.objid });
    const context = { generation: syncGeneration, selections: selectionsMade, edits: draftEdits };
    let result: DefaultReply;
    try {
      result = await postDefaultOrganization(payload, context.generation);
    } catch (error) {
      return checkDefaultAfterError(org, error, context);
    }
    if (typeof result !== 'string') return applyAcceptedDefault(org, result, context);

    // No POST was sent. Keep the active workspace and the user's draft.
    if (context.generation !== syncGeneration) throw new CanceledError();
    if (result === 'unchecked') {
      defaultUnconfirmed.value = true;
      throw new Error(DEFAULT_CHANGE_FAILED);
    }
    const current = currentOrganization.value;
    if (current) current.is_current_user_default = current.objid === savedDefaultId();
    if (!getOrganizationById.value(org.objid)) return unavailableDefault(org);
    return { organization_id: org.objid, changedElsewhere: true };
  }

  async function applyAcceptedDefault(
    org: Organization,
    result: UpdateDefaultOrganizationResponse,
    { generation, selections, edits }: DefaultContext
  ): Promise<UpdateDefaultOrganizationResponse & { unavailable?: true }> {
    // Logged out or switched account since: nothing here is that account's.
    if (generation !== syncGeneration) return result;
    // Counted once accepted, so a later change the server refuses can't keep
    // this one from moving the tab.
    lastDefaultChange = { objid: org.objid };
    defaultUnconfirmed.value = false;
    const change = lastDefaultChange;
    // Earlier selections have been answered by now and may have moved the
    // tab; the server holds this choice after them.
    const shown = currentOrganizationId.value;

    // The default belongs to the account, not to this tab: the flags move
    // even when the user has chosen another org since.
    organizations.value = organizations.value.map((o) => ({
      ...o,
      is_current_user_default: o.objid === org.objid,
    }));
    // A newer selection keeps its note; an older one is superseded.
    if (selectionsMade === selections) writePendingSelection(null);
    const refreshed = await refreshAfterDefaultChange(generation, change);

    if (generation !== syncGeneration || lastDefaultChange !== change) return result;

    // Preserve a later choice or route change, unless it selected the very
    // workspace the refreshed list just ruled out.
    const current = currentOrganizationId.value;
    const untouched = selectionsMade === selections && current === shown;
    const selected = getOrganizationById.value(org.objid);
    if (refreshed && !selected && (untouched || current === org.objid)) {
      followDefault(defaultOrganization.value, edits, refreshed);
      return { ...result, unavailable: true };
    }
    if (untouched) {
      followDefault(selected ?? { ...org, is_current_user_default: true }, edits, refreshed);
    }

    return result;
  }

  /**
   * Fetch pending invitations for an organization
   *
   * @param extid - The external ID for API calls
   */
  async function fetchInvitations(extid: string): Promise<OrganizationInvitation[]> {
    loading.value = true;

    try {
      const response = await $api.get(`/api/organizations/${extid}/invitations`);

      const result = gracefulParse(
        z.array(organizationInvitationSchema),
        response.data.records,
        'OrganizationInvitations'
      );
      if (!result.ok) {
        invitations.value = [];
        return [];
      }
      invitations.value = result.data;
      return invitations.value;
    } finally {
      loading.value = false;
    }
  }

  /**
   * Create an invitation for an organization
   *
   * @param extid - The external ID for API calls
   */
  async function createInvitation(
    extid: string,
    payload: CreateInvitationPayload
  ): Promise<OrganizationInvitation> {
    loading.value = true;

    try {
      const payloadResult = gracefulParse(createInvitationPayloadSchema, payload, 'CreateInvitationPayload');
      if (!payloadResult.ok) {
        throw new Error('Invalid invitation data.');
      }

      const response = await $api.post(`/api/organizations/${extid}/invitations`, payloadResult.data);

      const invResult = gracefulParse(organizationInvitationSchema, response.data.record, 'OrganizationInvitation');
      if (!invResult.ok) {
        throw new Error('Unable to create invitation. Please try again.');
      }
      invitations.value.push(invResult.data);

      return invResult.data;
    } finally {
      loading.value = false;
    }
  }

  /**
   * Resend an invitation
   *
   * @param extid - The external ID for API calls
   */
  async function resendInvitation(extid: string, id: string): Promise<void> {
    loading.value = true;

    try {
      const response = await $api.post(`/api/organizations/${extid}/invitations/${id}/resend`);

      // Members owns the list refresh and its visit guards. Update only the
      // matching cached row from the POST, never repopulate a cleared list.
      const result = organizationInvitationSchema.safeParse(response.data?.record);
      if (result.success && result.data.id === id && result.data.organization_id === extid) {
        invitations.value = invitations.value.map(invitation =>
          invitation.id === id && invitation.organization_id === extid ? result.data : invitation
        );
      }
    } finally {
      loading.value = false;
    }
  }

  /**
   * Revoke an invitation
   *
   * @param extid - The external ID for API calls
   */
  async function revokeInvitation(extid: string, id: string): Promise<void> {
    loading.value = true;

    try {
      await $api.delete(`/api/organizations/${extid}/invitations/${id}`);

      // Remove from invitations array
      invitations.value = invitations.value.filter((inv) => inv.id !== id);
    } finally {
      loading.value = false;
    }
  }

  function resetSelectionSync() {
    syncGeneration += 1;
    draftEdits = 0;
    lastDefaultChange = null;
    settingsExtid = undefined;
    queuedSelection = null;
    syncInFlight = null;
    writePendingSelection(null);
  }

  /**
   * Reset the store
   */
  function $reset() {
    pendingUpdates.clear();
    pendingInvitationActions.clear();
    pendingDetails.clear();
    lastSettingsSave.value = null;
    abort();
    resetSelectionSync();
    organizations.value = [];
    currentOrganization.value = null;
    invitations.value = [];
    _initialized.value = false;
    listRevision.value = 0;
    defaultUnconfirmed.value = false;
    loading.value = false;
  }

  // Watch bootstrap auth state and reset on logout
  // This ensures organization data is cleared when the user logs out
  //
  // Why no `immediate: true`:
  // - This watch handles the logout TRANSITION (authenticated → unauthenticated)
  // - On store initialization, state is already in default/reset form
  // - Adding `immediate` would cause unnecessary $reset() calls for anonymous users
  //
  // Edge cases to monitor:
  // - If org data ever persists across page loads (e.g., localStorage caching),
  //   consider adding `immediate: true` to clear stale data on init
  // - Currently Pinia stores initialize fresh, so this isn't needed
  const bootstrap = useBootstrapStore();
  watch(
    () => bootstrap.authenticated,
    (authenticated) => {
      if (!authenticated) {
        $reset();
      }
    }
  );

  // Initialize currentOrganization from bootstrap payload
  // This eliminates the race condition where domain context needs organization
  // before fetchOrganizations completes. Bootstrap provides organization from
  // server-side OrganizationLoader, ensuring it's available immediately.
  // It is also what restores the selection after a page load: the server
  // session remembers the last selectOrganization() (#4565), so there is no
  // client-side copy to restore from or to keep in agreement. The one thing
  // kept client-side is a note of a write the server has not answered yet
  // (see resumePendingSelection), which the server accepts or refuses.
  watch(
    () => bootstrap.organization,
    (bootstrapOrg) => {
      // Only seed if we don't already have a currentOrganization
      // This prevents a mid-session bootstrap refresh from replacing the
      // organization selected (or route-resolved) in this tab
      if (bootstrapOrg && !currentOrganization.value) {
        // Convert bootstrap org format to Organization type
        // Bootstrap provides minimal fields (objid, extid, display_name,
        // is_default, is_current_user_default, planid, current_user_role,
        // entitlements, limits)
        // Full data comes from fetchOrganization
        currentOrganization.value = {
          objid: bootstrapOrg.objid,
          extid: bootstrapOrg.extid,
          display_name: bootstrapOrg.display_name,
          description: null,
          owner_id: '',
          contact_email: null,
          is_default: bootstrapOrg.is_default,
          is_current_user_default: bootstrapOrg.is_current_user_default ?? false,
          planid: bootstrapOrg.planid ?? 'free_v1',
          current_user_role: bootstrapOrg.current_user_role ?? null,
          sharing_policy: bootstrapOrg.sharing_policy,
          sharing_policy_invalid: bootstrapOrg.sharing_policy_invalid,
          entitlements: bootstrapOrg.entitlements ?? null,
          plan_entitlements: bootstrapOrg.plan_entitlements,
          limits: bootstrapOrg.limits ?? null,
          // These fields will be populated when full org is fetched
          created: new Date(),
          updated: new Date(),
        } as Organization;

        loggingService.debug('[organizationStore] Initialized from bootstrap', { objid: bootstrapOrg.objid });
      }
    },
    { immediate: true }
  );

  return {
    // State
    organizations,
    currentOrganization,
    lastSettingsSave,
    invitations,
    pendingInvitationActions,
    invitationFinished,
    loading,
    _initialized,

    // Getters
    hasOrganizations,
    hasNonDefaultOrganizations,
    getOrganizationById,
    getOrganizationByExtid,
    hasQueuedSharingSave,
    defaultOrganization,
    defaultUnconfirmed,
    isInitialized,
    isListFetched,
    isListLoading,

    // Actions
    init,
    fetchOrganizations,
    refreshDirectory,
    fetchOrganization,
    createOrganization,
    updateOrganization,
    updateSharingPolicy,
    deleteOrganization,
    setCurrentOrganization,
    enterOrganizationSettings,
    noteDraftEdit,
    selectOrganization,
    setDefaultOrganization,
    fetchInvitations,
    createInvitation,
    resendInvitation,
    revokeInvitation,
    abort,
    $reset,
  };
});
