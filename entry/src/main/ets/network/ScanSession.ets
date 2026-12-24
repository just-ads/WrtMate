export class ScanSession {
  private stopped: boolean = false
  private pending: Set<() => void> = new Set<() => void>()

  get cancelled(): boolean {
    return this.stopped
  }

  track(abort: () => void): void {
    this.pending.add(abort)
  }

  untrack(abort: () => void): void {
    this.pending.delete(abort)
  }

  cancel(): void {
    this.stopped = true
    this.pending.forEach((abort: () => void) => {
      try {
        abort()
      } catch (_) {
        // One native request may already be closing. Still cancel the others.
        console.warn('取消在途网络请求失败')
      }
    })
    this.pending.clear()
  }
}
