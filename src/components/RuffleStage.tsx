import { useEffect, useRef } from 'react';
import { buildFlashVars, type RuffleRenderer } from '../game/types';

interface RufflePlayerElement extends HTMLElement {
  load: (config: Record<string, unknown>) => Promise<void>;
}

interface RuffleGlobal {
  newest: () => {
    createPlayer: () => RufflePlayerElement;
  };
  config?: Record<string, unknown>;
}

declare global {
  interface Window {
    RufflePlayer?: RuffleGlobal;
  }
}

interface RuffleStageProps {
  version: string;
  filename: string;
  renderer: RuffleRenderer;
  skipHash: boolean;
  reloadNonce: number;
  isFullscreen?: boolean;
  onRuntimeEvent: (level: 'info' | 'warn' | 'error', message: string) => void;
  onStageReady: () => void;
  onStageError: (err: string) => void;
}

const TARGET_MIN_DESKTOP_WIDTH = 680;
const TARGET_MIN_DESKTOP_HEIGHT = 400;

let ruffleScriptPromise: Promise<void> | null = null;

function ensureRuffleScript(): Promise<void> {
  if (window.RufflePlayer?.newest) {
    return Promise.resolve();
  }
  if (!ruffleScriptPromise) {
    ruffleScriptPromise = new Promise<void>((resolve, reject) => {
      window.RufflePlayer = window.RufflePlayer ?? ({} as RuffleGlobal);
      window.RufflePlayer.config = {
        publicPath: '/ruffle/',
      };
      const script = document.createElement('script');
      script.src = '/ruffle/ruffle.js';
      script.async = true;
      script.onload = () => resolve();
      script.onerror = () => reject(new Error('Failed to load Ruffle runtime from /ruffle/ruffle.js'));
      document.head.appendChild(script);
    });
  }
  return ruffleScriptPromise;
}

function applyVirtualDesktopStageLayout(outer: HTMLDivElement, stage: HTMLDivElement): number {
  const w = outer.clientWidth;
  const h = outer.clientHeight;
  if (w <= 0 || h <= 0) return 1;

  const scale = Math.min(1, h / TARGET_MIN_DESKTOP_HEIGHT, w / TARGET_MIN_DESKTOP_WIDTH);
  if (scale < 0.995) {
    const virtualW = Math.ceil(w / scale);
    const virtualH = Math.ceil(h / scale);
    stage.style.position = 'absolute';
    stage.style.left = '50%';
    stage.style.top = '50%';
    stage.style.width = `${virtualW}px`;
    stage.style.height = `${virtualH}px`;
    stage.style.transform = `translate(-50%, -50%) scale(${scale})`;
    stage.style.transformOrigin = 'center center';
  } else {
    stage.style.position = 'relative';
    stage.style.left = '';
    stage.style.top = '';
    stage.style.width = '100%';
    stage.style.height = '100%';
    stage.style.transform = '';
    stage.style.transformOrigin = '';
  }
  return scale;
}

export function RuffleStage({
  version,
  filename,
  renderer,
  skipHash,
  reloadNonce,
  isFullscreen = false,
  onRuntimeEvent,
  onStageReady,
  onStageError,
}: RuffleStageProps) {
  const outerRef = useRef<HTMLDivElement | null>(null);
  const containerRef = useRef<HTMLDivElement | null>(null);
  const onEventRef = useRef(onRuntimeEvent);
  const onReadyRef = useRef(onStageReady);
  const onErrorRef = useRef(onStageError);

  onEventRef.current = onRuntimeEvent;
  onReadyRef.current = onStageReady;
  onErrorRef.current = onStageError;

  useEffect(() => {
    const outer = outerRef.current;
    const container = containerRef.current;
    if (!outer || !container) return;

    applyVirtualDesktopStageLayout(outer, container);
    const observer = new ResizeObserver(() => {
      applyVirtualDesktopStageLayout(outer, container);
    });
    observer.observe(outer);
    return () => observer.disconnect();
  }, []);

  useEffect(() => {
    let disposed = false;
    let playerEl: RufflePlayerElement | null = null;
    const outer = outerRef.current;
    const container = containerRef.current;

    const origError = console.error;
    const origWarn = console.warn;
    let spamCount = 0;

    const intercept =
      (level: 'warn' | 'error', original: (...args: unknown[]) => void) =>
      (...args: unknown[]) => {
        const text = args.map((a) => (typeof a === 'string' ? a : String(a))).join(' ');
        if (/Stage3D|Context3D|AVM2|Signature|Error|Exception|Ruffle|ExternalResource|Island|Texture|ATF|Failed/i.test(text)) {
          if (spamCount < 25) {
            spamCount++;
            onEventRef.current(level, text.slice(0, 240));
          } else if (spamCount === 25) {
            spamCount++;
            onEventRef.current('warn', 'Repeated runtime messages throttled in log viewer.');
          }
        }
        original.apply(console, args);
      };

    console.error = intercept('error', origError);
    console.warn = intercept('warn', origWarn);

    const origDprDesc = Object.getOwnPropertyDescriptor(window, 'devicePixelRatio');
    const protoDprDesc = Object.getOwnPropertyDescriptor(Window.prototype, 'devicePixelRatio');
    const nativeDpr = window.devicePixelRatio || 1;
    let dprOverridden = false;

    const updateDprCap = () => {
      const targetDpr = isFullscreen ? Math.min(nativeDpr, 1.75) : Math.min(nativeDpr, 2);
      if (nativeDpr <= targetDpr) return;
      try {
        Object.defineProperty(window, 'devicePixelRatio', {
          configurable: true,
          get: () => targetDpr,
        });
        dprOverridden = true;
      } catch {
        dprOverridden = false;
      }
    };

    async function mountSwf() {
      if (!outer || !container) return;
      updateDprCap();
      applyVirtualDesktopStageLayout(outer, container);
      container.innerHTML = '';

      try {
        await ensureRuffleScript();
        if (disposed || !window.RufflePlayer?.newest) return;

        const scale = applyVirtualDesktopStageLayout(outer, container);
        updateDprCap();

        const ruffle = window.RufflePlayer.newest();
        playerEl = ruffle.createPlayer();
        playerEl.style.width = '100%';
        playerEl.style.height = '100%';
        playerEl.style.display = 'block';
        playerEl.style.touchAction = 'none';
        playerEl.style.userSelect = 'none';
        playerEl.style.webkitUserSelect = 'none';
        container.appendChild(playerEl);

        const origin = window.location.origin;
        const win = window as unknown as Record<string, unknown>;
        if (!win.SocialPoint) {
          win.SocialPoint = {
            FlashApi: () => ({}),
            RestApi: () => ({}),
            get: (key: string) => {
              if (key === 'jsVars') {
                return {
                  get: (sub: string) => {
                    if (sub === 'fb') return { user: { permissions: { userFriends: true } } };
                    if (sub === 'data') return { requests: { recent: {} } };
                    return {};
                  },
                };
              }
              return {};
            },
          };
        }

        const flashVars = buildFlashVars({
          origin,
          version,
          skipHash,
        });

        onEventRef.current(
          'info',
          `Launching Base_sec_${version}.swf (${renderer}${skipHash ? ', skipHash' : ', HMAC signed'}, stage=${container.clientWidth}x${container.clientHeight}, dpr=${window.devicePixelRatio})`,
        );

        const swfUrl =
          filename === 'Base_sec_5.1.1.swf'
            ? `/swf/${encodeURIComponent(filename)}?v=bgra4`
            : `/swf/${encodeURIComponent(filename)}`;

        await playerEl.load({
          url: swfUrl,
          parameters: flashVars,
          preferredRenderer: renderer,
          wmode: 'direct',
          quality: isFullscreen ? 'medium' : 'high',
          autoplay: 'on',
          unmuteOverlay: 'hidden',
          letterbox: 'off',
          scale: 'exactFit',
          forceScale: true,
          backgroundColor: '#070B14',
          allowScriptAccess: true,
          allowNetworking: 'all',
          logLevel: 'info',
          publicPath: '/ruffle/',
          maxExecutionDuration: 30,
          polyfills: true,
          urlRewriteRules: [
            [/^https?:\/\/[a-z0-9.-]+\.socialpointgames\.com\/(?:.*\/)?srv\/(.*)$/i, `${origin}/srv/$1`],
            [/^https?:\/\/[a-z0-9.-]+\.socialpoint\.es\/(?:.*\/)?srv\/(.*)$/i, `${origin}/srv/$1`],
            [/^https?:\/\/sp-translations\.socialpointgames\.com\/(.*)$/i, `${origin}/sp-translations/$1`],
            [/^https?:\/\/[a-z0-9.-]+\.socialpointgames\.com\/static\/dragoncity\/(.*)$/i, `${origin}/dc-static-v2/$1`],
            [/^https?:\/\/[a-z0-9.-]+\.socialpointgames\.com\/(.*)$/i, `${origin}/sp-generic/$1`],
          ],
        });

        if (!disposed) {
          applyVirtualDesktopStageLayout(outer, container);
          window.dispatchEvent(new Event('resize'));
          onReadyRef.current();
        }
      } catch (err) {
        if (!disposed) {
          const msg = err instanceof Error ? err.message : String(err);
          onEventRef.current('error', msg);
          onErrorRef.current(msg);
        }
      }
    }

    mountSwf();

    return () => {
      disposed = true;
      console.error = origError;
      console.warn = origWarn;
      if (dprOverridden) {
        try {
          if (origDprDesc) {
            Object.defineProperty(window, 'devicePixelRatio', origDprDesc);
          } else if (protoDprDesc) {
            delete (window as unknown as Record<string, unknown>).devicePixelRatio;
          }
        } catch {
          // Ignore cleanup errors
        }
      }
      if (container) {
        container.innerHTML = '';
      }
      playerEl = null;
    };
  }, [version, filename, renderer, skipHash, reloadNonce, isFullscreen]);

  return (
    <div
      ref={outerRef}
      data-testid="ruffle-stage"
      className={
        isFullscreen
          ? 'relative w-full h-full bg-[#070B14] overflow-hidden touch-none'
          : 'relative w-full h-full bg-[#070B14] rounded-lg overflow-hidden shadow-2xl border border-slate-800/80 touch-none'
      }
    >
      <div ref={containerRef} className="w-full h-full" />
    </div>
  );
}
