import { ModuleBase } from '../ModuleBase';
import { SdkCore } from '../SdkCore';
import { InternalConfig } from '../InternalConfig';
import { Utils } from '../Utils';
import { ConsentChangeSource, CountlyFeature } from '../../types/Types';

/**
 * Location is memory-only (per dev guide). Auto begin_session reads from the
 * config directly, so this module only drives the *post-init* setLocation /
 * disableLocation flows, which send a location request immediately when a
 * session is already running or auto-sessions are off.
 */
export class ModuleLocation extends ModuleBase {
  private core: SdkCore;
  private sessionStartedProvider: () => boolean = () => false;

  constructor(config: InternalConfig, core: SdkCore) {
    super(config);
    this.config.logger.v('[ModuleLocation] Initialising');
    this.core = core;
  }

  public setSessionStartedProvider(cb: () => boolean): void {
    this.sessionStartedProvider = cb;
  }

  public override async onInit(): Promise<void> {
    // If location consent is missing at init, ship a `location=` erasure to
    // wipe any server-side state held over from a previous session. The
    // integrator explicitly opting out via `cfg.location.disable()` follows
    // the same path. When consent IS given and a session will fuse the
    // location into begin_session, no init-time request is needed.
    if (!this.core.consentModule.hasConsent(CountlyFeature.LOCATION)) {
      const params: Record<string, string> = this.core.requestBuilder.baseParams();
      params['location'] = '';
      const body: string = Utils.buildQueryString(params);
      await this.core.requestQueue.enqueue(body);
      return;
    }
    if (this.config.locationDisabled) {
      const params: Record<string, string> = this.core.requestBuilder.baseParams();
      params['location'] = '';
      const body: string = Utils.buildQueryString(params);
      await this.core.requestQueue.enqueue(body);
    }
  }

  public async setLocation(country: string | null, city: string | null, gps: string | null, ip: string | null): Promise<void> {
    if (this.rejectIfHalted('ModuleLocation', 'setLocation')) return;
    if (!this.core.consentModule.hasConsent(CountlyFeature.LOCATION)) {
      this.config.logger.v('[ModuleLocation] setLocation, no location consent, ignored');
      return;
    }
    // SDK Behavior Settings `lt` killswitch, server-side disable.
    if (!this.config.serverConfig.locationTrackingEnabled) {
      this.config.logger.d('[ModuleLocation] setLocation, location tracking disabled by server config, ignored');
      return;
    }
    const anyNonNull: boolean = !!(country || city || gps || ip);
    if (anyNonNull) {
      this.config.locationDisabled = false;
    }
    if ((country && !city) || (!country && city)) {
      this.config.logger.w('[ModuleLocation] setLocation, country and city must be set together, the unpaired value will still be sent but may be ignored server-side');
    }
    this.config.initialLocationCountry = country;
    this.config.initialLocationCity = city;
    this.config.initialLocationGps = gps;
    this.config.initialLocationIp = ip;

    // Emit a standalone request when begin_session has already shipped OR
    // when sessions consent / sessionTracking is missing (so the SDK won't
    // get a chance to fuse later). Otherwise cache for fusion into the
    // next begin_session.
    const sessionsConsent: boolean = this.core.consentModule.hasConsent(CountlyFeature.SESSIONS);
    const sessionTrackingOn: boolean = this.config.serverConfig.sessionTrackingEnabled;
    const willFuseLater: boolean = !this.sessionStartedProvider() && sessionsConsent && sessionTrackingOn;
    if (!willFuseLater) {
      // Send immediately (without IP, IP only geolocates with begin_session).
      const params: Record<string, string> = this.core.requestBuilder.baseParams();
      if (country) params['country_code'] = country;
      if (city) params['city'] = city;
      if (gps) params['location'] = gps;
      const body: string = Utils.buildQueryString(params);
      await this.core.requestQueue.enqueue(body);
    }
  }

  public async disableLocation(): Promise<void> {
    if (this.rejectIfHalted('ModuleLocation', 'disableLocation')) return;
    this.config.locationDisabled = true;
    this.config.initialLocationCountry = null;
    this.config.initialLocationCity = null;
    this.config.initialLocationGps = null;
    this.config.initialLocationIp = null;

    const params: Record<string, string> = this.core.requestBuilder.baseParams();
    params['location'] = '';
    const body: string = Utils.buildQueryString(params);
    await this.core.requestQueue.enqueue(body);
  }

  public override async onConsentChanged(added: string[], removed: string[], source: ConsentChangeSource): Promise<void> {
    // While no consent is required, a change of the user reports a removal too, but the location keeps its consent.
    if (removed.indexOf(CountlyFeature.LOCATION) === -1 || this.core.consentModule.hasConsent(CountlyFeature.LOCATION)) return;
    this.config.initialLocationCountry = null;
    this.config.initialLocationCity = null;
    this.config.initialLocationGps = null;
    this.config.initialLocationIp = null;
    // The user that leaves keeps the location the server has.
    if (source === ConsentChangeSource.DeviceIDChangedNotMerged) return;
    const params: Record<string, string> = this.core.requestBuilder.baseParams();
    params['location'] = '';
    const body: string = Utils.buildQueryString(params);
    await this.core.requestQueue.enqueue(body);
  }
}
