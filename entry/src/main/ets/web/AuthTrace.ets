import { hilog } from '@kit.PerformanceAnalysisKit'
import { DEBUG } from 'BuildProfile'

// Debug diagnostics only. Never pass URLs, headers, bodies, error messages or session material.
export function authTrace(event: string): void {
  if (DEBUG) {
    hilog.info(0x0000, 'WrtAuthDiag', '%{public}s', event)
  }
}

export function traceCode(value: Object | undefined): string {
  return typeof value === 'number' && Number.isSafeInteger(value) ? String(value) : 'none'
}
