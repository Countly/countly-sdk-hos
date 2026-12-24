import { ModuleBase } from '../ModuleBase';
import { SdkCore } from '../SdkCore';
import { InternalConfig } from '../InternalConfig';
import { Utils } from '../Utils';
import { ListingFilters } from '../ServerConfig';
import { ConsentChangeSource, CountlyFeature, SegmentationMap, SegmentationValue } from '../../types/Types';

const PREDEFINED_KEYS: string[] = ['name', 'username', 'email', 'organization', 'phone', 'picture', 'gender', 'byear'];
const PICTURE_MAX_LEN: number = 4096;
const NUMBER_MODIFIERS: string[] = ['$inc', '$mul', '$max', '$min'];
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
 * Apart from that save before a different change, they do NOT enqueue
 * `user_details`; that ships only on explicit `save()` or a save-triggering
 * callsite (end of the init, recordEvent prelude, begin/update/end session,
 * heartbeat tick, device-id change). With no events buffered the
 * auto-trigger no-ops.
 *
 * Every flush and save runs in order on `this.chain`. A save takes the
 * buffers out when it is called (`settled`), so later changes belong to a
 * later request, and sends them when its entry runs. An event recorded while
 * something waits takes its place on the chain as well (`runAfterSave`), so
 * the requests keep the call order when the app does not await its calls.
 *
 * Without the "users" consent every mutation is ignored, and the consent's
 * removal drops what waits: nothing of it may be sent, also not later.
 */
export class ModuleUserProfile extends ModuleBase {
  private core: SdkCore;
  private predefined: Map<string, SegmentationValue> = new Map<string, SegmentationValue>();
  private customSet: Map<string, SegmentationValue> = new Map<string, SegmentationValue>();
  private modifiers: Map<string, PendingModifier> = new Map<string, PendingModifier>();
  private settled: Record<string, Object | null>[] = [];
  private chain: Promise<void> = Promise.resolve();
  /** How many entries of the chain have not finished yet. */
  private openEntries: number = 0;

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
      await this.save();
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

  /** True while changes wait to be saved, and while anything on the chain has not finished. */
  public hasPendingChanges(): boolean { return this.hasBufferedChanges() || this.openEntries > 0; }

  public setProperty(key: string, value: SegmentationValue): void {
    if (this.rejectIfHalted('ModuleUserProfile', 'setProperty')) return;
    if (Utils.isNullOrEmpty(key)) {
      this.warnInvalid('setProperty, empty key');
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
      if (key.length === 0) {
        this.warnInvalid('setProperties, empty key');
        continue;
      }
      if (value === null || value === undefined) {
        this.warnInvalid(`setProperties, null value for '${key}'`);
        continue;
      }
      if (holdsNonFiniteNumber(value)) {
        this.warnInvalid(`setProperties, the value for '${key}' is not a finite number`);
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
        modified = modified || this.modifiers.has(Utils.truncate(key, this.config.limits.maxKeyLength));
      }
    }
    if (modified) this.saveBeforeDifferentChange();
    for (let i = 0; i < accepted.length; i++) {
      const key: string = accepted[i];
      const given: SegmentationValue = data[key];
      // A copy, because the app can change its array before the save.
      const value: SegmentationValue = Array.isArray(given) ? (given as string[]).slice() : given;
      if (PREDEFINED_KEYS.indexOf(key) !== -1) {
        if (typeof value === 'string') {
          const maxLen: number = key === 'picture' ? PICTURE_MAX_LEN : this.config.limits.maxValueSize;
          this.predefined.set(key, value.length === 0 ? '' : Utils.truncate(value, maxLen));
        } else {
          this.predefined.set(key, value);
        }
      } else {
        const truncatedKey: string = Utils.truncate(key, this.config.limits.maxKeyLength);
        if (typeof value === 'string') {
          this.customSet.set(truncatedKey, Utils.truncate(value, this.config.limits.maxValueSize));
        } else {
          this.customSet.set(truncatedKey, value);
        }
      }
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
    this.addModifier('$setOnce', key, value);
  }
  public push(key: string, value: string): void {
    if (this.rejectIfHalted('ModuleUserProfile', 'push')) return;
    this.addModifier('$push', key, value);
  }
  public pushUnique(key: string, value: string): void {
    if (this.rejectIfHalted('ModuleUserProfile', 'pushUnique')) return;
    this.addModifier('$addToSet', key, value);
  }
  public pull(key: string, value: string): void {
    if (this.rejectIfHalted('ModuleUserProfile', 'pull')) return;
    this.addModifier('$pull', key, value);
  }

  /**
   * Public save entry, UNCONDITIONAL. Queues an unconditional task on the
   * chain so the explicit caller's "save now" intent isn't gated on the
   * events queue. Still goes through the chain for ordering (so a mutation
   * that fired auto-save just before doesn't double-enqueue with us).
   */
  public async save(): Promise<void> {
    if (this.rejectIfHalted('ModuleUserProfile', 'save')) return;
    await this.settleAndSave('explicit save');
  }

  /**
   * Saves waiting changes for the SDK itself, also while it stops: `save()` is
   * refused then. After it, everything recorded before the call is queued,
   * also what still waited on the chain.
   */
  public async saveIfPending(): Promise<void> {
    if (this.hasPendingChanges()) await this.settleAndSave('automatic save');
  }

  /**
   * Runs `record` after the waiting changes are saved and before any change
   * made after this call is, at once when nothing waits.
   */
  public async runAfterSave(record: () => void): Promise<void> {
    if (!this.hasPendingChanges()) {
      record();
      return;
    }
    if (this.hasBufferedChanges()) void this.settleAndSave('save before an event');
    void this.appendToChain(async (): Promise<void> => { record(); }, 'event after a save');
    // Not the promise of the entry: a failed save must not reject the call that records the event.
    await this.chain;
  }

  public override async onHalt(): Promise<void> {
    await this.saveIfPending();
  }

  public clear(): void {
    if (this.rejectIfHalted('ModuleUserProfile', 'clear')) return;
    this.emptyBuffers();
  }

  /** Whether changes wait that no save has taken out yet. */
  private hasBufferedChanges(): boolean {
    return this.predefined.size + this.customSet.size + this.modifiers.size > 0;
  }

  /** Forgets the changes that no save has taken out yet. */
  private emptyBuffers(): void {
    this.predefined = new Map<string, SegmentationValue>();
    this.customSet = new Map<string, SegmentationValue>();
    this.modifiers = new Map<string, PendingModifier>();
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
   * later user_details. Does NOT enqueue a `user_details` request, see the
   * class comment for what does. With no events the task no-ops.
   */
  private scheduleAutoSave(): Promise<void> {
    return this.appendToChain((): Promise<void> => this.gatedEventsFlushOnly(), 'auto events flush');
  }

  /**
   * Takes the changes out of the buffers now, so a change made after this
   * call belongs to a later request, and appends the chain entry that sends
   * them. Used by the public `save()` method so integrators (and
   * `saveUserProfileIfPending` callers) can land a user_details request
   * without first recording an event.
   */
  private settleAndSave(label: string): Promise<void> {
    const userDetails: Record<string, Object | null> | null = this.hasBufferedChanges() ? this.takeBufferedChanges() : null;
    if (userDetails !== null) this.settled.push(userDetails);
    return this.appendToChain((): Promise<void> => this.flushEventsThenSend(userDetails), label);
  }

  /**
   * Makes room for a change to a property whose pending change it cannot be
   * combined with: everything pending is saved, ahead of the new change.
   */
  private saveBeforeDifferentChange(): void {
    void this.settleAndSave('save before a different change');
  }

  /** Runs `task` after everything already on the chain; a failure is logged and does not stop later entries. */
  private appendToChain(task: () => Promise<void>, label: string): Promise<void> {
    this.openEntries++;
    const next: Promise<void> = this.chain.then(task).finally((): void => { this.openEntries--; });
    this.chain = next.catch((err: Object): void => {
      this.config.logger.e(`[ModuleUserProfile] ${label} failed: ${err}`);
    });
    return next;
  }

  private async gatedEventsFlushOnly(): Promise<void> {
    if (!this.core.hasPendingEvents()) return;
    await this.core.flushEvents();
  }

  /**
   * Sends the changes one save has taken out, unless they were dropped
   * meanwhile. Tradeoff: enqueue rejection drops the body, unlike the events,
   * which stay in their queue.
   */
  private async flushEventsThenSend(userDetails: Record<string, Object | null> | null): Promise<void> {
    // Order matters: events first so any in-memory event batch lands in the
    // request queue ahead of the user_details request.
    await this.core.flushEvents();
    this.dropChangesWithoutConsent();
    if (userDetails === null || this.settled.indexOf(userDetails) === -1) return;
    this.settled = this.settled.filter((waiting: Record<string, Object | null>): boolean => waiting !== userDetails);
    await this.enqueueUserDetails(userDetails);
  }

  /** Builds the `user_details` object from the buffered changes and empties the buffers. */
  private takeBufferedChanges(): Record<string, Object | null> {
    // An empty string deletes the property on the server, which reads it as null.
    const userDetails: Record<string, Object | null> = {};
    this.predefined.forEach((value: SegmentationValue, key: string): void => {
      userDetails[key] = value === '' ? null : (value as Object);
    });
    if (this.customSet.size + this.modifiers.size > 0) {
      const custom: Record<string, Object | null> = {};
      this.customSet.forEach((value: SegmentationValue, key: string): void => {
        custom[key] = value === '' ? null : (value as Object);
      });
      this.modifiers.forEach((modifier: PendingModifier, key: string): void => {
        const entry: Record<string, Object> = {};
        entry[modifier.op] = modifier.value as Object;
        custom[key] = entry as Object;
      });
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
    if (this.rejectWithoutConsent(modName)) return;
    if (Utils.isNullOrEmpty(key)) {
      this.warnInvalid(`${modName}, empty key`);
      return;
    }
    if (this.rejectInvalidValue(modName, key, value)) return;
    if (!ListingFilters.applyUserPropertyFilter(key, this.config.serverConfig)) {
      this.config.logger.d(`[ModuleUserProfile] addModifier, '${key}' filtered out by user-property filter, ignored`);
      return;
    }
    const truncatedKey: string = Utils.truncate(key, this.config.limits.maxKeyLength);
    const change: number | string = typeof value === 'string' ? Utils.truncate(value, this.config.limits.maxValueSize) : value;
    const current: PendingModifier | undefined = this.modifiers.get(truncatedKey);
    if (current === undefined || current.op !== modName || !combineInto(current, change)) {
      if (current !== undefined || this.customSet.has(truncatedKey)) this.saveBeforeDifferentChange();
      const isArray: boolean = ARRAY_MODIFIERS.indexOf(modName) !== -1;
      this.modifiers.set(truncatedKey, new PendingModifier(modName, isArray ? [change as string] : change));
    }
    this.applyCacheLimitToMods();
    this.scheduleAutoSave();
  }

  /**
   * True, with a warning, when a modifier cannot use the value. The type is
   * checked too, because a value read from JSON can be of any type.
   */
  private rejectInvalidValue(modName: string, key: string, value: number | string): boolean {
    let problem: string = '';
    if (NUMBER_MODIFIERS.indexOf(modName) === -1) {
      if (typeof value !== 'string') problem = 'the value is not a string';
    } else if (!Number.isFinite(value)) {
      problem = 'the value is not a finite number';
    } else if ((modName === '$inc' || modName === '$mul') && isStoredAsText(value as number)) {
      problem = 'the number is too long for the server';
    }
    if (problem === '') return false;
    this.warnInvalid(`${modName} for '${key}', ${problem}`);
    return true;
  }

  /** Logs that a call or a value is ignored, and counts it for the health check. */
  private warnInvalid(what: string): void {
    this.config.logger.w(`[ModuleUserProfile] ${what}, ignored`);
    this.config.logger.healthCode('w700');
  }

  /**
   * SDK Behavior Settings `upcl` enforcement: cap distinct custom keys at
   * the server-configured `userPropertyCacheLimit`, dropping the oldest.
   */
  private applyCustomCacheLimit(): void {
    this.dropOldest(this.customSet, 'applyCustomCacheLimit');
  }

  /** `upcl` enforcement for modified properties: drops the oldest ones beyond the limit. */
  private applyCacheLimitToMods(): void {
    this.dropOldest(this.modifiers, 'applyCacheLimitToMods');
  }

  /** Removes the first inserted entries of `changes` beyond `userPropertyCacheLimit`. */
  private dropOldest<T>(changes: Map<string, T>, caller: string): void {
    const limit: number = this.config.serverConfig.userPropertyCacheLimit;
    const dropCount: number = changes.size - limit;
    if (dropCount <= 0) return;
    const oldest: string[] = Array.from(changes.keys()).slice(0, dropCount);
    for (let i = 0; i < oldest.length; i++) {
      changes.delete(oldest[i]);
    }
    this.config.logger.d(`[ModuleUserProfile] ${caller}, dropped ${dropCount} oldest key(s) to fit upcl=${limit}`);
  }

}

/** Whether the value is, or is an array that holds, a number JSON cannot carry (NaN, Infinity). */
function holdsNonFiniteNumber(value: SegmentationValue): boolean {
  const values: Object[] = Array.isArray(value) ? value as Object[] : [value as Object];
  return values.some((one: Object): boolean => typeof one === 'number' && !Number.isFinite(one));
}

/**
 * Whether the server turns this number into text, which it does when the
 * rounded number has more than 16 characters. It then refuses to increment
 * or multiply by it, together with every other change of the same request.
 */
function isStoredAsText(value: number): boolean {
  return Math.round(value).toString().length > 16;
}

/**
 * Combines `value` into a pending modifier of the same operator, as the SDK
 * development guide defines. Returns false, leaving it unchanged, when the
 * sum or product would not be finite or would exceed MAX_COMBINED_NUMBER.
 */
function combineInto(pending: PendingModifier, value: number | string): boolean {
  if (Array.isArray(pending.value)) {
    (pending.value as string[]).push(value as string);
    return true;
  }
  if (pending.op === '$setOnce') return true;
  const current: number = pending.value as number;
  const next: number = value as number;
  if (pending.op === '$max' || pending.op === '$min') {
    pending.value = pending.op === '$max' ? Math.max(current, next) : Math.min(current, next);
    return true;
  }
  const combined: number = pending.op === '$inc' ? current + next : current * next;
  if (!Number.isFinite(combined) || Math.abs(combined) > MAX_COMBINED_NUMBER) return false;
  pending.value = combined;
  return true;
}
