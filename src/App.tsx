import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { Activity, Play, Power, RotateCcw, RefreshCw, SlidersHorizontal, X } from 'lucide-react';
import { RuffleStage } from './components/RuffleStage';
import { DiagnosticsDrawer, type RuntimeLogEntry } from './components/DiagnosticsDrawer';
import type { PlayerState, RequestLogEntry, RuffleRenderer, SwfVersionMeta } from './game/types';

function readInitialParam(key: string, fallback: string): string {
  if (typeof window === 'undefined') return fallback;
  return new URLSearchParams(window.location.search).get(key) ?? fallback;
}

export default function App() {
  const [versions, setVersions] = useState<SwfVersionMeta[]>([]);
  const [selectedVersion, setSelectedVersion] = useState<string>(() =>
    readInitialParam('version', '5.1.1'),
  );
  const [renderer, setRenderer] = useState<RuffleRenderer>(() => {
    const param = readInitialParam('renderer', 'wgpu-webgl');
    if (param === 'webgpu' || param === 'webgl' || param === 'canvas' || param === 'wgpu-webgl') {
      return param;
    }
    return 'wgpu-webgl';
  });
  const [skipHash, setSkipHash] = useState<boolean>(false);
  const [reloadNonce, setReloadNonce] = useState<number>(0);
  const [drawerOpen, setDrawerOpen] = useState<boolean>(false);
  const [iosControlsOpen, setIosControlsOpen] = useState<boolean>(false);
  const isIosApp = useMemo(() => readInitialParam('ios', '0') === '1', []);
  const [isPoweredOff, setIsPoweredOff] = useState<boolean>(
    () => readInitialParam('autoplay', '1') === '0',
  );
  const [stageStatus, setStageStatus] = useState<'paused' | 'loading' | 'running' | 'error'>(() =>
    readInitialParam('autoplay', '1') === '0' ? 'paused' : 'loading',
  );
  const [stageError, setStageError] = useState<string | null>(null);
  const [player, setPlayer] = useState<PlayerState | null>(null);
  const [serverLogs, setServerLogs] = useState<RequestLogEntry[]>([]);
  const [runtimeLogs, setRuntimeLogs] = useState<RuntimeLogEntry[]>([]);
  const nextRuntimeId = useRef(1);

  useEffect(() => {
    document.body.dataset.state = isPoweredOff ? 'paused' : stageStatus;
  }, [isPoweredOff, stageStatus]);

  useEffect(() => {
    let active = true;
    fetch('/api/versions')
      .then((res) => res.json())
      .then((data: { versions?: SwfVersionMeta[] }) => {
        if (!active || !Array.isArray(data.versions)) return;
        setVersions(data.versions);
        if (
          data.versions.length > 0 &&
          !data.versions.some((item) => item.version === selectedVersion)
        ) {
          setSelectedVersion(data.versions[0].version);
        }
      })
      .catch(() => {
        // Handled cleanly via fallback state
      });
    return () => {
      active = false;
    };
  }, [selectedVersion]);

  const refreshState = useCallback(() => {
    fetch('/api/state')
      .then((res) => res.json())
      .then((data: { player?: PlayerState; logs?: RequestLogEntry[] }) => {
        if (data.player) setPlayer(data.player);
        if (Array.isArray(data.logs)) setServerLogs(data.logs);
      })
      .catch(() => {
        // Ignore transient poll errors
      });
  }, []);

  useEffect(() => {
    if (isPoweredOff) return;
    refreshState();
    const timer = window.setInterval(refreshState, drawerOpen ? 1500 : 5000);
    return () => window.clearInterval(timer);
  }, [refreshState, drawerOpen, isPoweredOff]);

  const handleRuntimeEvent = useCallback((level: 'info' | 'warn' | 'error', message: string) => {
    const entry: RuntimeLogEntry = {
      id: nextRuntimeId.current++,
      ts: new Date().toLocaleTimeString('en-US', { hour12: false }),
      level,
      message,
    };
    setRuntimeLogs((prev) => [entry, ...prev].slice(0, 80));
  }, []);

  const activeMeta = useMemo(() => {
    return (
      versions.find((v) => v.version === selectedVersion) ?? {
        version: selectedVersion,
        filename: `Base_sec_${selectedVersion}.swf`,
        sizeBytes: 6922306,
        engine: Number(selectedVersion.split('.')[0]) >= 3 ? 'Stage3D (Starling)' : 'DisplayList (2D)',
        isLatest: selectedVersion === '5.1.1',
        major: Number(selectedVersion.split('.')[0]) || 5,
        minor: Number(selectedVersion.split('.')[1]) || 1,
        patch: Number(selectedVersion.split('.')[2]) || 1,
      }
    );
  }, [versions, selectedVersion]);

  const handleVersionChange = (nextVersion: string) => {
    setStageStatus('loading');
    setStageError(null);
    setSelectedVersion(nextVersion);
  };

  const handleRendererChange = (nextRenderer: RuffleRenderer) => {
    setStageStatus('loading');
    setStageError(null);
    setRenderer(nextRenderer);
  };

  const handleReload = () => {
    setIsPoweredOff(false);
    setStageStatus('loading');
    setStageError(null);
    setReloadNonce((n) => n + 1);
  };

  const handleTogglePower = () => {
    if (isPoweredOff) {
      setIsPoweredOff(false);
      setStageStatus('loading');
      setStageError(null);
    } else {
      setIsPoweredOff(true);
      setStageStatus('paused');
      setStageError(null);
    }
  };

  const handleResetSave = async () => {
    await fetch('/api/reset-save', { method: 'POST' });
    refreshState();
    handleReload();
  };

  const hasStage3DWarning = runtimeLogs.some(
    (log) => /Context3D|Stage3D/i.test(log.message) && log.level !== 'info',
  );

  return (
    <div
      className={
        isIosApp
          ? 'fixed inset-0 w-full h-full overflow-hidden bg-[#070B14] text-slate-100 select-none'
          : 'min-h-screen bg-[#0B111E] text-slate-100 flex flex-col'
      }
    >
      {isIosApp && !iosControlsOpen && (
        <button
          type="button"
          onClick={() => setIosControlsOpen(true)}
          aria-label="Mostrar controles"
          className="fixed bottom-2 left-2 z-30 inline-flex items-center gap-1 px-2.5 py-1 rounded bg-slate-950/75 hover:bg-slate-900/95 border border-slate-700/70 text-[11px] text-slate-300 backdrop-blur-sm"
        >
          <SlidersHorizontal className="w-3 h-3" />
          <span>{activeMeta.version}</span>
        </button>
      )}

      {(!isIosApp || iosControlsOpen) && (
        <div
          className={
            isIosApp
              ? 'fixed top-2 inset-x-3 z-40 rounded-lg border border-slate-700/80 bg-[#11192B]/95 backdrop-blur px-3 py-2 flex flex-wrap items-center justify-between gap-2 shadow-2xl'
              : 'border-b border-slate-800/80 bg-[#11192B] flex flex-wrap items-center justify-between px-5 py-3 gap-4'
          }
        >
          <div className="flex items-center gap-4 min-w-0">
            <h1 className="font-display text-lg font-bold tracking-wide text-amber-400 whitespace-nowrap shrink-0">
              Dragon City
            </h1>
            <div className="hidden sm:flex items-center gap-2 text-xs text-slate-400 whitespace-nowrap">
              <span className="font-mono-tabular text-slate-200">{activeMeta.version}</span>
              <span aria-hidden="true">·</span>
              <span>{activeMeta.engine}</span>
              <span aria-hidden="true">·</span>
              <span className="font-mono-tabular">
                {(activeMeta.sizeBytes / (1024 * 1024)).toFixed(2)} MB
              </span>
            </div>
          </div>

          <div className="flex items-center flex-wrap gap-2.5">
          <div className="flex items-center gap-2">
            <label htmlFor="version-select" className="text-xs text-slate-400 whitespace-nowrap">
              Build
            </label>
            <select
              id="version-select"
              value={selectedVersion}
              onChange={(e) => handleVersionChange(e.target.value)}
              className="bg-[#0B111E] border border-slate-700/80 rounded-md px-2.5 py-1.5 text-xs text-slate-100 font-mono-tabular focus:outline-none focus:ring-2 focus:ring-amber-500/50"
            >
              {versions.length === 0 ? (
                <option value="5.1.1">5.1.1 · Stage3D (Latest)</option>
              ) : (
                versions.map((item) => (
                  <option key={item.version} value={item.version}>
                    {item.version} · {item.engine}
                  </option>
                ))
              )}
            </select>
          </div>

          <div className="flex items-center gap-2">
            <label htmlFor="renderer-select" className="text-xs text-slate-400 whitespace-nowrap">
              Renderer
            </label>
            <select
              id="renderer-select"
              value={renderer}
              onChange={(e) => handleRendererChange(e.target.value as RuffleRenderer)}
              className="bg-[#0B111E] border border-slate-700/80 rounded-md px-2.5 py-1.5 text-xs text-slate-100 font-mono-tabular focus:outline-none focus:ring-2 focus:ring-amber-500/50"
            >
              <option value="wgpu-webgl">wgpu-webgl</option>
              <option value="webgpu">webgpu</option>
              <option value="webgl">webgl</option>
              <option value="canvas">canvas</option>
            </select>
          </div>

          <button
            type="button"
            onClick={() => {
              setSkipHash((prev) => !prev);
              handleReload();
            }}
            aria-pressed={skipHash}
            className={`px-3 py-1.5 rounded-md text-xs font-medium border transition-colors whitespace-nowrap shrink-0 ${
              skipHash
                ? 'bg-amber-500/15 border-amber-500/50 text-amber-300'
                : 'bg-[#0B111E] border-slate-700/80 text-slate-300 hover:text-slate-100'
            }`}
          >
            {skipHash ? 'Bypass Hash: On' : 'HMAC Signed'}
          </button>

          <button
            type="button"
            onClick={handleTogglePower}
            aria-pressed={!isPoweredOff}
            className={`inline-flex items-center gap-1.5 px-3 py-1.5 rounded-md text-xs font-semibold border transition-colors whitespace-nowrap shrink-0 ${
              isPoweredOff
                ? 'bg-emerald-500 border-emerald-400 text-slate-950 hover:bg-emerald-400'
                : 'bg-rose-950/60 border-rose-700/70 text-rose-200 hover:bg-rose-900/70'
            }`}
          >
            {isPoweredOff ? <Play className="w-3.5 h-3.5" /> : <Power className="w-3.5 h-3.5" />}
            {isPoweredOff ? 'Encender' : 'Apagar'}
          </button>

          <button
            type="button"
            onClick={handleReload}
            className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-md text-xs font-semibold bg-amber-500 text-slate-950 hover:bg-amber-400 transition-colors whitespace-nowrap shrink-0"
          >
            <RefreshCw className="w-3.5 h-3.5" />
            Reload
          </button>

          <button
            type="button"
            onClick={handleResetSave}
            aria-label="Reset local save data"
            className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-md text-xs font-medium bg-[#0B111E] border border-slate-700/80 text-slate-300 hover:text-slate-100 hover:border-slate-600 transition-colors whitespace-nowrap shrink-0"
          >
            <RotateCcw className="w-3.5 h-3.5" />
            Reset Save
          </button>

          <button
            type="button"
            onClick={() => setDrawerOpen((prev) => !prev)}
            aria-expanded={drawerOpen}
            className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-md text-xs font-medium bg-[#0B111E] border border-slate-700/80 text-slate-200 hover:border-slate-600 transition-colors whitespace-nowrap shrink-0"
          >
            <Activity className="w-3.5 h-3.5" />
            Activity
          </button>

          {isIosApp && (
            <button
              type="button"
              onClick={() => setIosControlsOpen(false)}
              aria-label="Cerrar controles"
              className="inline-flex items-center gap-1 px-2.5 py-1.5 rounded-md text-xs font-medium bg-slate-800 text-slate-200 hover:bg-slate-700 whitespace-nowrap shrink-0"
            >
              <X className="w-3.5 h-3.5" />
            </button>
          )}
        </div>
      </div>
      )}

      <main
        className={
          isIosApp
            ? 'w-full h-full'
            : 'flex-1 flex flex-col items-center justify-center p-4 sm:p-6'
        }
      >
        <div className={isIosApp ? 'w-full h-full' : 'w-full max-w-[1360px] flex flex-col gap-3'}>
          {stageError && (
            <div
              role="alert"
              className="px-4 py-3 rounded-lg bg-rose-950/50 border border-rose-800/70 text-xs text-rose-200 flex items-center justify-between gap-4"
            >
              <span>{stageError}</span>
              <button
                type="button"
                onClick={handleReload}
                className="px-3 py-1 rounded bg-rose-800/70 hover:bg-rose-700 text-rose-100 font-medium whitespace-nowrap shrink-0"
              >
                Retry
              </button>
            </div>
          )}

          {hasStage3DWarning && activeMeta.major >= 3 && (
            <div className="px-4 py-2.5 rounded-lg bg-[#131C2E] border border-amber-500/35 text-xs text-slate-200 flex flex-wrap items-center justify-between gap-3">
              <span>
                Build {activeMeta.version} uses Starling Stage3D. If Context3D stalls in your browser, you can switch directly to the latest 2D DisplayList build (2.6.6) or Classic 2014 (0.7.3).
              </span>
              <div className="flex items-center gap-2 shrink-0">
                <button
                  type="button"
                  onClick={() => handleVersionChange('2.6.6')}
                  className="px-3 py-1.5 rounded bg-amber-500 text-slate-950 font-semibold hover:bg-amber-400 transition-colors whitespace-nowrap"
                >
                  Run 2.6.6 (2D)
                </button>
                <button
                  type="button"
                  onClick={() => handleVersionChange('0.7.3')}
                  className="px-3 py-1.5 rounded bg-slate-800 text-slate-100 font-medium hover:bg-slate-700 transition-colors whitespace-nowrap"
                >
                  Run 0.7.3
                </button>
              </div>
            </div>
          )}

          <div className={`w-full mx-auto ${isIosApp ? 'h-full' : 'h-[min(76vh,680px)]'}`}>
            {isPoweredOff ? (
              <div
                data-testid="emulator-paused"
                className="w-full h-full bg-[#070B14] rounded-lg border border-slate-800/80 shadow-2xl flex flex-col items-center justify-center gap-4 px-6 text-center"
              >
                <div className="w-12 h-12 rounded-full bg-slate-900 border border-slate-700/80 flex items-center justify-center text-slate-400">
                  <Power className="w-5 h-5" />
                </div>
                <div className="space-y-1 max-w-sm">
                  <h2 className="text-base font-semibold text-slate-100">Preview del emulador apagada</h2>
                  <p className="text-xs text-slate-400">
                    Ruffle, WebGL y el servidor del juego están en pausa para no consumir recursos.
                  </p>
                </div>
                <button
                  type="button"
                  onClick={handleTogglePower}
                  className="inline-flex items-center gap-2 px-4 py-2 rounded-md text-xs font-semibold bg-amber-500 text-slate-950 hover:bg-amber-400 transition-colors"
                >
                  <Play className="w-3.5 h-3.5" />
                  Encender emulador
                </button>
              </div>
            ) : (
              <RuffleStage
                version={activeMeta.version}
                filename={activeMeta.filename}
                renderer={renderer}
                skipHash={skipHash}
                reloadNonce={reloadNonce}
                isFullscreen={isIosApp}
                onRuntimeEvent={handleRuntimeEvent}
                onStageReady={() => setStageStatus('running')}
                onStageError={(err) => {
                  setStageStatus('error');
                  setStageError(err);
                }}
              />
            )}
          </div>
        </div>
      </main>

      <DiagnosticsDrawer
        open={drawerOpen}
        onClose={() => setDrawerOpen(false)}
        player={player}
        serverLogs={serverLogs}
        runtimeLogs={runtimeLogs}
        activeVersion={activeMeta.version}
        activeEngine={activeMeta.engine}
        activeRenderer={renderer}
      />
    </div>
  );
}
