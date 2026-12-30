export type EngineKind = 'Stage3D (Starling)' | 'DisplayList (2D)';
export type RuffleRenderer = 'wgpu-webgl' | 'webgpu' | 'webgl' | 'canvas';

export interface SwfVersionMeta {
  version: string;
  filename: string;
  sizeBytes: number;
  engine: EngineKind;
  isLatest: boolean;
  major: number;
  minor: number;
  patch: number;
}

export interface FlashVarsConfig {
  origin: string;
  version: string;
  userId?: string;
  sessionId?: string;
  language?: string;
  skipHash?: boolean;
}

export interface PlayerItem {
  id: number;
  item_id: number;
  x: number;
  y: number;
  orientation: number;
  level: number;
  collected_at: number;
  units?: number[];
  attrs?: Record<string, unknown>;
  build_finish_at?: number;
  data?: Record<string, unknown>;
}

export interface PlayerDragon {
  id: number;
  item_id: number;
  level: number;
  xp?: number;
  in_habitat?: number;
}

export interface PlayerState {
  pid: string;
  name: string;
  level: number;
  xp: number;
  gold: number;
  cash: number;
  food: number;
  pvpLevel: number;
  expansions: number[];
  items: PlayerItem[];
  dragons?: PlayerDragon[];
  work?: Record<string, unknown[]>;
  completedGoals?: number[];
  gifts: unknown[];
  updatedAt: number;
}

export interface RequestLogEntry {
  id: number;
  ts: string;
  method: string;
  path: string;
  query: string;
  status: number;
  note?: string;
}

export function buildFlashVars(config: FlashVarsConfig): Record<string, string> {
  const userId = config.userId ?? '100000000000001';
  const sessionId = config.sessionId ?? 'dc_local_session_01';
  const language = config.language ?? 'en';
  const cleanOrigin = config.origin.replace(/\/$/, '');
  const parts = config.version.split('.');
  const shortVersion = parts.length >= 2 ? `${parts[0]}.${parts[1]}` : config.version;

  const vars: Record<string, string> = {
    urlServicesBase: `${cleanOrigin}/`,
    servicesBaseURL: `${cleanOrigin}/`,
    baseUrl: `${cleanOrigin}/`,
    baseURL: `${cleanOrigin}/`,
    staticUrl: `${cleanOrigin}/dc-static-v2/assets/`,
    fb_sig_user: userId,
    externalId: userId,
    user_id: userId,
    userId,
    session_id: sessionId,
    sessionId,
    user_key: 'local_dev_key',
    platform: 'facebook',
    language,
    lang: language,
    environment: 'prod',
    env: 'prod',
    clientVersion: config.version,
    shortClientVersion: shortVersion,
    use_assets_opt: '1',
    user_currency: 'USD',
    flash_version: 'WIN 32,0,0,465',
  };

  if (config.skipHash) {
    vars.skiphash12341 = '1';
  }

  return vars;
}
