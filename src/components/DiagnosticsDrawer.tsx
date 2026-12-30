import { X } from 'lucide-react';
import type { PlayerState, RequestLogEntry } from '../game/types';

export interface RuntimeLogEntry {
  id: number;
  ts: string;
  level: 'info' | 'warn' | 'error';
  message: string;
}

interface DiagnosticsDrawerProps {
  open: boolean;
  onClose: () => void;
  player: PlayerState | null;
  serverLogs: RequestLogEntry[];
  runtimeLogs: RuntimeLogEntry[];
  activeVersion: string;
  activeEngine: string;
  activeRenderer: string;
}

export function DiagnosticsDrawer({
  open,
  onClose,
  player,
  serverLogs,
  runtimeLogs,
  activeVersion,
  activeEngine,
  activeRenderer,
}: DiagnosticsDrawerProps) {
  if (!open) return null;

  return (
    <aside
      aria-label="Server and runtime diagnostics"
      className="fixed inset-y-0 right-0 z-40 w-full max-w-md bg-[#11192B] border-l border-slate-800 shadow-2xl flex flex-col"
    >
      <div className="flex items-center justify-between px-5 py-4 border-b border-slate-800">
        <div>
          <h2 className="text-sm font-semibold text-slate-100">Session & Network Activity</h2>
          <p className="text-xs text-slate-400 mt-0.5 font-mono-tabular">
            {activeVersion} · {activeEngine} · {activeRenderer}
          </p>
        </div>
        <button
          type="button"
          onClick={onClose}
          aria-label="Close activity panel"
          className="p-2 rounded-md text-slate-400 hover:text-slate-100 hover:bg-slate-800 transition-colors"
        >
          <X className="w-4 h-4" />
        </button>
      </div>

      <div className="flex-1 overflow-y-auto px-5 py-4 space-y-6">
        {player && (
          <section aria-label="Player profile snapshot">
            <h3 className="text-xs font-semibold text-slate-300 mb-3">Local Player Save</h3>
            <div className="grid grid-cols-2 gap-3 bg-[#0B111E] border border-slate-800/80 rounded-lg p-3.5 text-xs">
              <div>
                <div className="text-slate-400">Level</div>
                <div className="font-mono-tabular text-sm font-semibold text-slate-100 mt-0.5">
                  {player.level}
                </div>
              </div>
              <div>
                <div className="text-slate-400">Gold</div>
                <div className="font-mono-tabular text-sm font-semibold text-amber-400 mt-0.5">
                  {player.gold.toLocaleString()}
                </div>
              </div>
              <div>
                <div className="text-slate-400">Gems</div>
                <div className="font-mono-tabular text-sm font-semibold text-emerald-400 mt-0.5">
                  {player.cash.toLocaleString()}
                </div>
              </div>
              <div>
                <div className="text-slate-400">Food</div>
                <div className="font-mono-tabular text-sm font-semibold text-sky-400 mt-0.5">
                  {player.food.toLocaleString()}
                </div>
              </div>
            </div>
          </section>
        )}

        <section aria-label="Ruffle runtime output">
          <h3 className="text-xs font-semibold text-slate-300 mb-2">Ruffle Runtime Output</h3>
          <div className="bg-[#0B111E] border border-slate-800/80 rounded-lg divide-y divide-slate-800/60 max-h-56 overflow-y-auto">
            {runtimeLogs.length === 0 ? (
              <div className="p-3 text-xs text-slate-500">No runtime events recorded yet.</div>
            ) : (
              runtimeLogs.map((entry) => (
                <div key={entry.id} className="p-2.5 text-xs">
                  <div className="flex items-center gap-2 text-[11px] font-mono-tabular text-slate-500">
                    <span
                      className={
                        entry.level === 'error'
                          ? 'text-rose-400 font-medium'
                          : entry.level === 'warn'
                            ? 'text-amber-400 font-medium'
                            : 'text-emerald-400 font-medium'
                      }
                    >
                      {entry.level.toUpperCase()}
                    </span>
                    <span aria-hidden="true">·</span>
                    <span>{entry.ts}</span>
                  </div>
                  <p className="text-slate-200 mt-1 break-words font-mono-tabular text-[11px] leading-relaxed">
                    {entry.message}
                  </p>
                </div>
              ))
            )}
          </div>
        </section>

        <section aria-label="PHP stub requests">
          <h3 className="text-xs font-semibold text-slate-300 mb-2">Backend Requests</h3>
          <div className="bg-[#0B111E] border border-slate-800/80 rounded-lg divide-y divide-slate-800/60 max-h-64 overflow-y-auto">
            {serverLogs.length === 0 ? (
              <div className="p-3 text-xs text-slate-500">Waiting for SWF requests...</div>
            ) : (
              serverLogs.map((log) => (
                <div key={log.id} className="p-2.5 text-xs font-mono-tabular">
                  <div className="flex items-center justify-between gap-2">
                    <span className="text-slate-200 truncate">
                      {log.method} {log.path}
                    </span>
                    <span className={log.status >= 400 ? 'text-rose-400' : 'text-emerald-400'}>
                      {log.status}
                    </span>
                  </div>
                  {log.note && <div className="text-slate-400 text-[11px] mt-0.5 truncate">{log.note}</div>}
                </div>
              ))
            )}
          </div>
        </section>
      </div>
    </aside>
  );
}
