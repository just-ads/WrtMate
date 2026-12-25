// ArkUI may defer @Prop updates while a page is hidden. Stop work in the
// lifecycle callback itself, and resume only once both surfaces are visible.
type Listener = (active: boolean) => void

class Foreground {
  private ability: boolean = false
  private page: boolean = false
  private listeners: Set<Listener> = new Set<Listener>()

  get active(): boolean {
    return this.ability && this.page
  }

  setAbility(value: boolean): void {
    this.update(value, this.page)
  }

  setPage(value: boolean): void {
    this.update(this.ability, value)
  }

  subscribe(listener: Listener): void {
    this.listeners.add(listener)
  }

  unsubscribe(listener: Listener): void {
    this.listeners.delete(listener)
  }

  private update(ability: boolean, page: boolean): void {
    const before = this.active
    this.ability = ability
    this.page = page
    if (before !== this.active) {
      this.listeners.forEach((listener: Listener) => listener(this.active))
    }
  }
}

export const foreground = new Foreground()
