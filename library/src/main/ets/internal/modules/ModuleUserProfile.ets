import { ModuleBase } from '../ModuleBase';
import { SdkCore } from '../SdkCore';
import { InternalConfig } from '../InternalConfig';
import { Utils } from '../Utils';
import { ListingFilters } from '../ServerConfig';
import { ConsentChangeSource, CountlyFeature, SegmentationMap, SegmentationValue } from '../../types/Types';

const PREDEFINED_KEYS: string[] = ['name', 'username', 'email', 'organization', 'phone', 'picture', 'gender', 'byear'];
const PICTURE_MAX_LEN: number = 4096;
const ARRAY_MODIFIERS: string[] = ['$push', '$addToSet', '$pull'];
// The server stores longer numbers as text, so a combined value stays within this.
const MAX_COMBINED_NUMBER: number = 999999999999999;

/** One pending modifier of a custom property: its operator ($inc, $push, ...) and value. */
class PendingModifier {
  op: string;
  value: number | string | string[];

  constructor(op: string, value: number | string | string[]) {
    this.op = op;
    this.value = value;
  }
}

/**
 * Buffered user-profile edits. Predefined fields go at the JSON top level;
 * everything else is nested under "custom". A modified property is sent as
 * `"<property>": { "<op>": value }`.
 *
 * Until a save, the same modifier called again on a property is combined
 * with the pending one (increments add up, push collects, ...), and a new
 * plain value replaces the pending one. Any other change to a property that
 * has a pending change saves the pending changes first, so the requests keep
 * the call order.
 *
 * Mutation methods (setProperty / setProperties / modifiers / clear)
 * auto-trigger an EVENTS-ONLY flush when the events queue is non-empty.
 * They do NOT enqueue `user_details`;
 * that ships only on explicit `save()` or a save-triggering callsite
 * (recordEvent prelude, begin/update/end session, heartbeat tick,
 * device-id change). With no events buffered the auto-trigger no-ops.
 *
 * Every flush and save runs in order on `this.chain`. A save takes the
 * buffers out synchronously when its entry runs, after the changes settled
 * before a different change (`settled`), which go first in call order.
 *
 * Without the "users" consent every mutation is ignored, and the consent's
 * removal drops what waits: nothing of it may be sent, also not later.
 */
export class ModuleUserProfile extends ModuleBase {
  private core: SdkCore;
  private predefined: Record<string, SegmentationValue> = {};
  private customSet: Record<string, SegmentationValue> = {};
  private modifiers: Record<string, PendingModifier> = {};
  private pending: boolean = false;
  private settled: Record<string, Object | null>[] = [];
  private chain: Promise<void> = Promise.resolve();

  constructor(config: InternalConfig, core: SdkCore) {
    super(config);
    this.config.logger.v('[ModuleUserProfile] Initialising');
    this.core = core;
  }

  public override async onInit(): Promise<void> {
    // Apply initial user properties HERE, not in the constructor. Defer so
    // ModuleConsent exists (its ctor runs later in CountlyInstance) and so
    // `limits` has been populated from any SBS response.
    const keys: string[] = Object.keys(this.config.initialUserProperties);
    if (keys.length > 0) {
      this.setProperties(this.config.initialUserProperties);
    }
  }

  public override consentWillChange(added: string[], removed: string[], source: ConsentChangeSource): Promise<void> {
    this.dropChangesWithoutConsent();
    return Promise.resolve();
  }

  public override onConsentChanged(added: string[], removed: string[], source: ConsentChangeSource): Promise<void> {
    // A device ID change takes the consents away only after `consentWillChange`.
    this.dropChangesWithoutConsent();
    return Promise.resolve();
  }

  /** True while changes wait to be saved, including those settled before a different change. */
  public hasPendingChanges(): boolean { return this.pending || this.settled.length > 0; }

  public setProperty(key: string, value: SegmentationValue): void {
    if (this.rejectIfHalted('ModuleUserProfile', 'setProperty')) return;
    if (Utils.isNullOrEmpty(key)) {
      this.config.logger.w('[ModuleUserProfile] setProperty, empty key, ignored');
      return;
    }
    const one: SegmentationMap = {};
    one[key] = value;
    this.setProperties(one);
  }

  public setProperties(data: SegmentationMap): void {
    if (this.rejectIfHalted('ModuleUserProfile', 'setProperties')) return;
    if (this.rejectWithoutConsent('setProperties')) return;
    const keys: string[] = Object.keys(data);
    const accepted: string[] = [];
    let modified: boolean = false;
    for (let i = 0; i < keys.length; i++) {
      const key: string = keys[i];
      const value: SegmentationValue = data[key];
      if (value === null || value === undefined) {
        this.config.logger.w(`[ModuleUserProfile] setProperties, null value for '${key}', ignored`);
        continue;
      }
      // SDK Behavior Settings user-property filter (upb/upw). Predefined
      // keys ride through unfiltered, they're SDK-owned and dashboards
      // depend on `name` / `email` / etc. always being present.
      if (PREDEFINED_KEYS.indexOf(key) === -1
          && !ListingFilters.applyUserPropertyFilter(key, this.config.serverConfig)) {
        this.config.logger.d(`[ModuleUserProfile] setProperties, '${key}' filtered out by user-property filter, ignored`);
        continue;
      }
      accepted.push(key);
      if (PREDEFINED_KEYS.indexOf(key) === -1) {
        modified = modified || this.modifiers[Utils.truncate(key, this.config.limits.maxKeyLength)] !== undefined;
      }
    }
    if (modified) this.saveBeforeDifferentChange();
    for (let i = 0; i < accepted.length; i++) {
      const key: string = accepted[i];
      const value: SegmentationValue = data[key];
      if (PREDEFINED_KEYS.indexOf(key) !== -1) {
        if (typeof value === 'string') {
          const maxLen: number = key === 'picture' ? PICTURE_MAX_LEN : this.config.limits.maxValueSize;
          this.predefined[key] = value.length === 0 ? '' : Utils.truncate(value, maxLen);
        } else {
          this.predefined[key] = value;
        }
      } else {
        const truncatedKey: string = Utils.truncate(key, this.config.limits.maxKeyLength);
        if (typeof value === 'string') {
          this.customSet[truncatedKey] = Utils.truncate(value, this.config.limits.maxValueSize);
        } else {
          this.customSet[truncatedKey] = value;
        }
      }
      this.pending = true;
    }
    this.applyCustomCacheLimit();
    this.scheduleAutoSave();
  }

  public increment(key: string): void {
    if (this.rejectIfHalted('ModuleUserProfile', 'increment')) return;
    this.addModifier('$inc', key, 1);
  }
  public incrementBy(key: string, value: number): void {
    if (this.rejectIfHalted('ModuleUserProfile', 'incrementBy')) return;
    this.addModifier('$inc', key, value);
  }
  public multiply(key: string, value: number): void {
    if (this.rejectIfHalted('ModuleUserProfile', 'multiply')) return;
    this.addModifier('$mul', key, value);
  }
  public saveMax(key: string, value: number): void {
    if (this.rejectIfHalted('ModuleUserProfile', 'saveMax')) return;
    this.addModifier('$max', key, value);
  }
  public saveMin(key: string, value: number): void {
    if (this.rejectIfHalted('ModuleUserProfile', 'saveMin')) return;
    this.addModifier('$min', key, value);
  }
  public setOnce(key: string, value: string): void {
    if (this.rejectIfHalted('ModuleUserProfile', 'setOnce')) return;
    this.addModifier('$setOnce', key, Utils.truncate(value, this.config.limits.maxValueSize));
  }
  public push(key: string, value: string): void {
    if (this.rejectIfHalted('ModuleUserProfile', 'push')) return;
    this.addModifier('$push', key, Utils.truncate(value, this.config.limits.maxValueSize));
  }
  public pushUnique(key: string, value: string): void {
    if (this.rejectIfHalted('ModuleUserProfile', 'pushUnique')) return;
    this.addModifier('$addToSet', key, Utils.truncate(value, this.config.limits.maxValueSize));
  }
  public pull(key: string, value: string): void {
    if (this.rejectIfHalted('ModuleUserProfile', 'pull')) return;
    this.addModifier('$pull', key, Utils.truncate(value, this.config.limits.maxValueSize));
  }

  /**
   * Public save entry, UNCONDITIONAL. Queues an unconditional task on the
   * chain so the explicit caller's "save now" intent isn't gated on the
   * events queue. Still goes through the chain for ordering (so a mutation
   * that fired auto-save just before doesn't double-enqueue with us).
   */
  public async save(): Promise<void> {
    if (this.rejectIfHalted('ModuleUserProfile', 'save')) return;
    await this.scheduleUnconditionalSave();
  }

  public clear(): void {
    if (this.rejectIfHalted('ModuleUserProfile', 'clear')) return;
    this.emptyBuffers();
  }

  /** Forgets the changes that no save has taken out yet. */
  private emptyBuffers(): void {
    this.predefined = {};
    this.customSet = {};
    this.modifiers = {};
    this.pending = false;
  }

  /** Drops everything that waits when the users consent is missing. */
  private dropChangesWithoutConsent(): void {
    if (this.core.consentModule.hasConsent(CountlyFeature.USERS)) return;
    this.emptyBuffers();
    this.settled = [];
  }

  /** Guard of every mutation: true, with a log, when the users consent is missing. */
  private rejectWithoutConsent(methodName: string): boolean {
    if (this.core.consentModule.hasConsent(CountlyFeature.USERS)) return false;
    this.config.logger.v(`[ModuleUserProfile] ${methodName}, no users consent, ignored`);
    return true;
  }

  /**
   * Mutation auto-trigger: when properties change while events are pending,
   * flush the events queue so the wire ordering puts events before any
   * later user_details. Does NOT enqueue a `user_details` request, that
   * only ships on explicit `save()` or a save-triggering callsite
   * (recordEvent prelude, begin/end session, heartbeat, device-id change).
   * With no events the task no-ops.
   */
  private scheduleAutoSave(): Promise<void> {
    return this.appendToChain((): Promise<void> => this.gatedEventsFlushOnly(), 'auto events flush');
  }

  /**
   * Explicit-save chain entry, flushes events first (so the wire orders
   * events= before user_details=) and then ships the bundled user_details.
   * Used by the public `save()` method so integrators (and
   * `saveUserProfileIfPending` callers) can land a user_details request
   * without first recording an event.
   */
  private scheduleUnconditionalSave(): Promise<void> {
    return this.appendToChain((): Promise<void> => this.flushEventsThenSave(true), 'explicit save');
  }

  /** Runs `task` after everything already on the chain; a failure is logged and does not stop later entries. */
  private appendToChain(task: () => Promise<void>, label: string): Promise<void> {
    const next: Promise<void> = this.chain.then(task);
    this.chain = next.catch((err: Object): void => {
      this.config.logger.e(`[ModuleUserProfile] ${label} failed: ${err}`);
    });
    return next;
  }

  private async gatedEventsFlushOnly(): Promise<void> {
    if (!this.core.hasPendingEvents()) return;
    await this.core.flushEvents();
  }

  private async flushEventsThenSave(includePending: boolean): Promise<void> {
    // Order matters: events first so any in-memory event batch lands in the
    // request queue ahead of the user_details request.
    await this.core.flushEvents();
    await this.saveInternal(includePending);
  }

  /**
   * Sends the settled changes, oldest first, then (with `includePending`)
   * the buffers. All of it is taken out synchronously before awaiting
   * enqueue, so a change made meanwhile owns a later request instead of
   * being sent twice or out of order. Tradeoff: enqueue rejection drops the
   * body, same drop-on-failure model as ModuleEvents.flushEventQueue.
   */
  private async saveInternal(includePending: boolean): Promise<void> {
    this.dropChangesWithoutConsent();
    const requests: Record<string, Object | null>[] = this.settled;
    this.settled = [];
    if (includePending && this.pending) requests.push(this.takePendingChanges());
    // All at once: while one of them waits for the storage, a device ID change could reach the later ones.
    await Promise.all(requests.map((userDetails: Record<string, Object | null>): Promise<void> => this.enqueueUserDetails(userDetails)));
  }

  /**
   * Makes room for a change to a property whose pending change it cannot be
   * combined with: everything pending is saved, ahead of the new change.
   */
  private saveBeforeDifferentChange(): void {
    this.settled.push(this.takePendingChanges());
    this.appendToChain((): Promise<void> => this.flushEventsThenSave(false), 'save before a different change');
  }

  /** Builds the `user_details` object from the pending changes and empties the buffers. */
  private takePendingChanges(): Record<string, Object | null> {
    // An empty string deletes the property on the server, which reads it as null.
    const userDetails: Record<string, Object | null> = {};
    const predKeys: string[] = Object.keys(this.predefined);
    for (let i = 0; i < predKeys.length; i++) {
      const k: string = predKeys[i];
      const v: SegmentationValue = this.predefined[k];
      userDetails[k] = v === '' ? null : (v as Object);
    }
    const custom: Record<string, Object | null> = {};
    const customKeys: string[] = Object.keys(this.customSet);
    for (let i = 0; i < customKeys.length; i++) {
      const k: string = customKeys[i];
      const v: SegmentationValue = this.customSet[k];
      custom[k] = v === '' ? null : (v as Object);
    }
    const modKeys: string[] = Object.keys(this.modifiers);
    for (let i = 0; i < modKeys.length; i++) {
      const modifier: PendingModifier = this.modifiers[modKeys[i]];
      const entry: Record<string, Object> = {};
      entry[modifier.op] = modifier.value as Object;
      custom[modKeys[i]] = entry as Object;
    }
    if (Object.keys(custom).length > 0) {
      userDetails['custom'] = custom as Object | null;
    }
    this.emptyBuffers();
    return userDetails;
  }

  /** Queues one `user_details` request. */
  private async enqueueUserDetails(userDetails: Record<string, Object | null>): Promise<void> {
    const params: Record<string, string> = this.core.requestBuilder.baseParams();
    params['user_details'] = JSON.stringify(userDetails);
    await this.core.requestQueue.enqueue(Utils.buildQueryString(params));
  }

  /**
   * Records one modifier. The same modifier on a property that has it
   * pending is combined with it; any other pending change of the property
   * is saved first.
   */
  private addModifier(modName: string, key: string, value: number | string): void {
    if (Utils.isNullOrEmpty(key)) return;
    if (this.rejectWithoutConsent(modName)) return;
    if (typeof value === 'number' && !Number.isFinite(value)) {
      this.config.logger.w(`[ModuleUserProfile] ${modName} for '${key}', the value is not a finite number, ignored`);
      return;
    }
    if (!ListingFilters.applyUserPropertyFilter(key, this.config.serverConfig)) {
      this.config.logger.d(`[ModuleUserProfile] addModifier, '${key}' filtered out by user-property filter, ignored`);
      return;
    }
    const truncatedKey: string = Utils.truncate(key, this.config.limits.maxKeyLength);
    const current: PendingModifier | undefined = this.modifiers[truncatedKey];
    if (current === undefined || current.op !== modName || !combineInto(current, value)) {
      if (current !== undefined || this.customSet[truncatedKey] !== undefined) this.saveBeforeDifferentChange();
      const isArray: boolean = ARRAY_MODIFIERS.indexOf(modName) !== -1;
      this.modifiers[truncatedKey] = new PendingModifier(modName, isArray ? [value as string] : value);
    }
    this.pending = true;
    this.applyCacheLimitToMods();
    this.scheduleAutoSave();
  }

  /**
   * SDK Behavior Settings `upcl` enforcement: cap distinct custom keys at
   * the server-configured `userPropertyCacheLimit`, dropping the oldest.
   */
  private applyCustomCacheLimit(): void {
    this.customSet = this.keepNewest(this.customSet, 'applyCustomCacheLimit');
  }

  /** `upcl` enforcement for modified properties: drops the oldest ones beyond the limit. */
  private applyCacheLimitToMods(): void {
    this.modifiers = this.keepNewest(this.modifiers, 'applyCacheLimitToMods');
  }

  /**
   * The newest `userPropertyCacheLimit` entries of `record`, in insertion
   * order. ArkTS strict mode bans `delete record[key]`, so survivors go into
   * a new Record.
   */
  private keepNewest<T>(record: Record<string, T>, caller: string): Record<string, T> {
    const limit: number = this.config.serverConfig.userPropertyCacheLimit;
    const keys: string[] = Object.keys(record);
    if (keys.length <= limit) return record;
    const dropCount: number = keys.length - limit;
    const rebuilt: Record<string, T> = {};
    for (let i = dropCount; i < keys.length; i++) {
      rebuilt[keys[i]] = record[keys[i]];
    }
    this.config.logger.d(`[ModuleUserProfile] ${caller}, dropped ${dropCount} oldest key(s) to fit upcl=${limit}`);
    return rebuilt;
  }

}

/**
 * Combines `value` into a pending modifier of the same operator, as the SDK
 * development guide defines. Returns false, leaving it unchanged, when the
 * combined number would not be finite or would exceed MAX_COMBINED_NUMBER.
 */
function combineInto(pending: PendingModifier, value: number | string): boolean {
  if (Array.isArray(pending.value)) {
    (pending.value as string[]).push(value as string);
    return true;
  }
  if (pending.op === '$setOnce') return true;
  const current: number = pending.value as number;
  const next: number = value as number;
  let combined: number;
  switch (pending.op) {
    case '$inc': combined = current + next; break;
    case '$mul': combined = current * next; break;
    case '$max': combined = Math.max(current, next); break;
    case '$min': combined = Math.min(current, next); break;
    default: return false;
  }
  if (!Number.isFinite(combined) || Math.abs(combined) > MAX_COMBINED_NUMBER) return false;
  pending.value = combined;
  return true;
}
