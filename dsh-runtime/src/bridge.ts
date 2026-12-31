/**
 * Bidirectional JS <-> Swift WKWebView bridge for FreeMusic's on-device DSH runtime.
 * Falls back cleanly to standard fetch / injectable test handlers when run in Node tests.
 */

export interface NativeBridgeMessageHandler {
  postMessage(body: unknown): void
}

declare global {
  interface Window {
    webkit?: {
      messageHandlers?: {
        freeMusic?: NativeBridgeMessageHandler
      }
    }
    FreeMusicDSH?: unknown
  }
}

export type DSHUIEvent =
  | { type: 'ready'; version: string }
  | { type: 'status'; status: string }
  | { type: 'text_delta'; text: string }
  | { type: 'reasoning_delta'; text: string }
  | { type: 'tool_start'; callId: string; name: string; args: Record<string, unknown> }
  | { type: 'tool_end'; callId: string; name: string; result: unknown; isError: boolean }
  | { type: 'assistant_message'; text: string; reasoning?: string }
  | { type: 'error'; message: string }

interface PendingToolRequest {
  resolve(value: unknown): void
  reject(error: Error): void
}

interface ActiveFetchStream {
  status?: number
  chunks: string[]
  done: boolean
  error?: Error
  wake?: () => void
}

export type TestToolHandler = (name: string, args: Record<string, unknown>, signal?: AbortSignal) => Promise<unknown>
export type TestEventListener = (event: DSHUIEvent) => void

export class NativeBridge {
  private seq = 0
  private readonly pendingTools = new Map<string, PendingToolRequest>()
  private readonly activeFetches = new Map<string, ActiveFetchStream>()
  private testToolHandler?: TestToolHandler
  private testEventListener?: TestEventListener

  setTestHandlers(options: {
    onTool?: TestToolHandler
    onEvent?: TestEventListener
  }): void {
    this.testToolHandler = options.onTool
    this.testEventListener = options.onEvent
  }

  hasWebKitBridge(): boolean {
    return typeof window !== 'undefined' && Boolean(window.webkit?.messageHandlers?.freeMusic)
  }

  private nextId(prefix: string): string {
    this.seq += 1
    return `${prefix}_${Date.now()}_${this.seq}`
  }

  private postNative(payload: Record<string, unknown>): void {
    if (this.hasWebKitBridge()) {
      window.webkit!.messageHandlers!.freeMusic!.postMessage(payload)
    }
  }

  emitEvent(event: DSHUIEvent): void {
    if (this.testEventListener) {
      this.testEventListener(event)
    }
    this.postNative({ type: 'event', event })
  }

  async invokeTool(
    name: string,
    args: Record<string, unknown>,
    signal?: AbortSignal,
  ): Promise<unknown> {
    if (signal?.aborted) {
      throw new Error(`Tool "${name}" aborted before execution`)
    }
    if (this.testToolHandler) {
      return this.testToolHandler(name, args, signal)
    }
    if (!this.hasWebKitBridge()) {
      throw new Error(`Native bridge unavailable for tool "${name}"`)
    }

    const requestId = this.nextId('tool')
    return new Promise<unknown>((resolve, reject) => {
      const onAbort = () => {
        if (this.pendingTools.delete(requestId)) {
          this.postNative({ type: 'abort_tool', requestId })
          reject(new Error(`Tool "${name}" canceled`))
        }
      }
      signal?.addEventListener('abort', onAbort, { once: true })

      this.pendingTools.set(requestId, {
        resolve: (value) => {
          signal?.removeEventListener('abort', onAbort)
          resolve(value)
        },
        reject: (err) => {
          signal?.removeEventListener('abort', onAbort)
          reject(err)
        },
      })

      this.postNative({
        type: 'invoke_tool',
        requestId,
        name,
        args,
      })
    })
  }

  resolveTool(requestId: string, resultJson: string | unknown): void {
    const pending = this.pendingTools.get(requestId)
    if (!pending) return
    this.pendingTools.delete(requestId)
    if (typeof resultJson === 'string') {
      try {
        pending.resolve(JSON.parse(resultJson))
      } catch {
        pending.resolve(resultJson)
      }
    } else {
      pending.resolve(resultJson)
    }
  }

  rejectTool(requestId: string, errorMessage: string): void {
    const pending = this.pendingTools.get(requestId)
    if (!pending) return
    this.pendingTools.delete(requestId)
    pending.reject(new Error(errorMessage || 'Native tool failed'))
  }

  /**
   * Stream an HTTP POST response as UTF-8 text chunks.
   * On iOS WKWebView, routes through Swift URLSession (bypassing CORS & injecting Keychain API key).
   * Outside WKWebView (Node/browser tests), falls back to standard fetch().
   */
  async *fetchStream(
    request: {
      url: string
      method: string
      headers: Record<string, string>
      body: string
    },
    signal?: AbortSignal,
  ): AsyncIterable<string> {
    if (!this.hasWebKitBridge()) {
      const response = await globalThis.fetch(request.url, {
        method: request.method,
        headers: request.headers,
        body: request.body,
        signal,
      })
      if (!response.ok) {
        const errText = await response.text().catch(() => '')
        throw new Error(`HTTP ${response.status}: ${errText.slice(0, 400)}`)
      }
      if (!response.body) {
        const text = await response.text()
        if (text) yield text
        return
      }
      const reader = response.body.getReader()
      const decoder = new TextDecoder()
      try {
        while (true) {
          const { done, value } = await reader.read()
          if (done) break
          const decoded = decoder.decode(value, { stream: true })
          if (decoded) yield decoded
        }
        const tail = decoder.decode()
        if (tail) yield tail
      } finally {
        reader.releaseLock()
      }
      return
    }

    const requestId = this.nextId('fetch')
    const stream: ActiveFetchStream = { chunks: [], done: false }
    this.activeFetches.set(requestId, stream)

    const onAbort = () => {
      stream.error = new Error('Request aborted')
      stream.done = true
      stream.wake?.()
      this.postNative({ type: 'native_fetch_abort', requestId })
    }
    signal?.addEventListener('abort', onAbort, { once: true })

    this.postNative({
      type: 'native_fetch_start',
      requestId,
      url: request.url,
      method: request.method,
      headers: request.headers,
      body: request.body,
    })

    try {
      while (true) {
        while (stream.chunks.length > 0) {
          yield stream.chunks.shift()!
        }
        if (stream.error) throw stream.error
        if (stream.done) break
        await new Promise<void>((resolve) => {
          stream.wake = resolve
        })
      }
    } finally {
      signal?.removeEventListener('abort', onAbort)
      this.activeFetches.delete(requestId)
    }
  }

  onFetchHead(requestId: string, status: number): void {
    const stream = this.activeFetches.get(requestId)
    if (!stream) return
    stream.status = status
    if (status < 200 || status >= 300) {
      stream.error = new Error(`HTTP ${status}`)
    }
  }

  onFetchChunk(requestId: string, chunk: string): void {
    const stream = this.activeFetches.get(requestId)
    if (!stream) return
    if (stream.status !== undefined && (stream.status < 200 || stream.status >= 300)) {
      stream.error = new Error(`HTTP ${stream.status}: ${chunk.slice(0, 400)}`)
      stream.done = true
      stream.wake?.()
      return
    }
    stream.chunks.push(chunk)
    stream.wake?.()
  }

  onFetchEnd(requestId: string, errorMessage?: string): void {
    const stream = this.activeFetches.get(requestId)
    if (!stream) return
    if (errorMessage) {
      stream.error = new Error(errorMessage)
    }
    stream.done = true
    stream.wake?.()
  }
}
