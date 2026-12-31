/**
 * Promise-aware browser AsyncLocalStorage shim for single-agent WKWebView execution.
 * Preserves the store across async boundaries until the returned Promise settles.
 */
export class AsyncLocalStorage<T> {
  private readonly stack: Array<T | undefined> = []

  getStore(): T | undefined {
    return this.stack.length > 0 ? this.stack[this.stack.length - 1] : undefined
  }

  run<R>(store: T, callback: (...args: unknown[]) => R, ...args: unknown[]): R {
    this.stack.push(store)
    let popped = false
    const pop = () => {
      if (popped) return
      popped = true
      const idx = this.stack.lastIndexOf(store)
      if (idx !== -1) this.stack.splice(idx, 1)
    }

    try {
      const result = callback(...args)
      if (
        result !== null
        && (typeof result === 'object' || typeof result === 'function')
        && typeof (result as { then?: unknown }).then === 'function'
      ) {
        return (result as unknown as Promise<unknown>).finally(pop) as R
      }
      pop()
      return result
    } catch (err) {
      pop()
      throw err
    }
  }

  exit<R>(callback: (...args: unknown[]) => R, ...args: unknown[]): R {
    return this.run(undefined as unknown as T, callback, ...args)
  }

  enterWith(store: T): void {
    if (this.stack.length > 0) this.stack[this.stack.length - 1] = store
    else this.stack.push(store)
  }

  disable(): void {
    this.stack.length = 0
  }
}

export default { AsyncLocalStorage }
