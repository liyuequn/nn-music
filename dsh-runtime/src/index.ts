import { Context } from '@deepseek-ai/cordis'
import LlmRuntime, { createUserMessage } from '@deepseek-ai/dsh-llm'
import SessionStore, { SessionId } from '@deepseek-ai/dsh-session'
import SessionProjectionRegistry from '@deepseek-ai/dsh-session-projection'
import SystemPrompt from '@deepseek-ai/dsh-system-prompt'
import ToolRuntime from '@deepseek-ai/dsh-tools'
import AgentRegistry, { type Agent } from '@deepseek-ai/dsh-agent'
import AgentLoop from '@deepseek-ai/dsh-agent-loop'
import { NativeBridge, type DSHUIEvent, type TestEventListener, type TestToolHandler } from './bridge.ts'
import { DeepSeekMobileAdapter, type DeepSeekMobileConfig } from './deepseek-adapter.ts'
import { FREEMUSIC_SYSTEM_PROMPT, registerFreeMusicTools } from './freemusic-tools.ts'

export { NativeBridge, DeepSeekMobileAdapter, FREEMUSIC_SYSTEM_PROMPT }
export type { DSHUIEvent, DeepSeekMobileConfig }

export interface FreeMusicRuntimeOptions {
  baseURL?: string
  apiKey?: string
  model?: string
  onTool?: TestToolHandler
  onEvent?: TestEventListener
  customAdapter?: DeepSeekMobileAdapter
}

export interface DeviceContextSnapshot {
  nowPlaying?: { videoId: string; title: string; artist: string; isPlaying: boolean; currentTime?: number; duration?: number } | null
  playbackMode?: string
  sleepTimer?: string | null
  localTrackCount?: number
  playlists?: Array<{ name: string; count: number }>
  recentTracks?: Array<{ videoId: string; title: string; artist: string }>
  userMemories?: string[]
}

export interface HydrateContextPayload {
  memories?: string[]
  recentTurns?: Array<{ role: 'user' | 'assistant'; text: string }>
}

export interface FreeMusicRuntimeController {
  readonly bridge: NativeBridge
  readonly ctx: Context
  configure(patch: Partial<DeepSeekMobileConfig> & { model?: string }): Promise<void>
  hydrateContext(payload: HydrateContextPayload): void
  sendMessage(text: string, deviceContext?: DeviceContextSnapshot): Promise<void>
  cancel(): void
  resetSession(): Promise<void>
  whenIdle(): Promise<void>
  dispose(): Promise<void>
  // Native bridge callbacks invoked by Swift WKWebView evaluateJavaScript
  resolveTool(requestId: string, resultJson: string | unknown): void
  rejectTool(requestId: string, errorMessage: string): void
  onFetchHead(requestId: string, status: number): void
  onFetchChunk(requestId: string, chunk: string): void
  onFetchEnd(requestId: string, errorMessage?: string): void
}

export async function createFreeMusicRuntime(
  options: FreeMusicRuntimeOptions = {},
): Promise<FreeMusicRuntimeController> {
  const bridge = new NativeBridge()
  if (options.onTool || options.onEvent) {
    bridge.setTestHandlers({ onTool: options.onTool, onEvent: options.onEvent })
  }

  let currentModel = options.model || 'deepseek-chat'
  const adapter = options.customAdapter ?? new DeepSeekMobileAdapter(bridge, {
    baseURL: options.baseURL || 'https://api.deepseek.com/v1',
    apiKey: options.apiKey,
    defaultModel: currentModel,
  })

  const ctx = new Context()
  await ctx.plugin(LlmRuntime)
  await ctx.plugin(SessionStore)
  await ctx.plugin(SessionProjectionRegistry)
  await ctx.plugin(SystemPrompt, {
    includeHarnessIdentity: false,
    includeRuntimeContext: false,
    personaPrefix: FREEMUSIC_SYSTEM_PROMPT,
  })
  await ctx.plugin(ToolRuntime)
  await ctx.plugin(AgentRegistry)
  await ctx.plugin(AgentLoop, { agents: [] })

  ctx.llm.registerAdapter(['deepseek'], adapter)
  registerFreeMusicTools(ctx, bridge)

  let activeAgent: Agent | null = null
  let sessionCounter = 0
  let savedMemories: string[] = []
  let pendingPriorTurns: Array<{ role: 'user' | 'assistant'; text: string }> = []

  // Forward live DSH Agent lifecycle & streaming chunks to Swift UI
  ctx.on('agent/status', ({ agent, status }) => {
    if (agent !== activeAgent) return
    bridge.emitEvent({ type: 'status', status })
  })

  ctx.on('agent/assistant-stream', ({ agent, frame }) => {
    if (agent !== activeAgent) return
    if (frame.type === 'chunk') {
      const chunk = frame.chunk
      if (chunk.type === 'text-delta') {
        bridge.emitEvent({ type: 'text_delta', text: chunk.text })
      } else if (chunk.type === 'reasoning-delta') {
        bridge.emitEvent({ type: 'reasoning_delta', text: chunk.text })
      } else if (chunk.type === 'finish' && (chunk.reason.kind === 'error' || chunk.reason.kind === 'aborted')) {
        bridge.emitEvent({
          type: 'error',
          message: chunk.reason.failure.message || `LLM ${chunk.reason.kind}`,
        })
      }
    }
  })

  ctx.on('session/event', (session, event) => {
    if (!activeAgent || session.id !== activeAgent.id) return
    if (event.type === 'tool/call') {
      const data = event.data as { callId?: string; name?: string; args?: Record<string, unknown> }
      bridge.emitEvent({
        type: 'tool_start',
        callId: String(data.callId ?? ''),
        name: String(data.name ?? ''),
        args: (data.args && typeof data.args === 'object') ? data.args : {},
      })
    } else if (event.type === 'tool/result') {
      const data = event.data as {
        callId?: string
        name?: string
        result?: unknown
        isError?: boolean
        message?: { content?: Array<{ type: string; text?: string }>; isError?: boolean; toolCallId?: string }
      }
      const rawText = data.message?.content
        ?.filter((b) => b.type === 'text')
        .map((b) => b.text ?? '')
        .join('\n') ?? ''
      let parsedResult: unknown = rawText
      if (rawText) {
        try {
          parsedResult = JSON.parse(rawText)
        } catch {
          parsedResult = rawText
        }
      }
      bridge.emitEvent({
        type: 'tool_end',
        callId: String(data.callId ?? data.message?.toolCallId ?? ''),
        name: String(data.name ?? ''),
        result: parsedResult,
        isError: Boolean(data.isError ?? data.message?.isError),
      })
    } else if (event.type === 'assistant/message') {
      const data = event.data as {
        message?: { content?: Array<{ type: string; text?: string }> }
      }
      const blocks = data.message?.content ?? []
      const text = blocks.filter((b) => b.type === 'text').map((b) => b.text ?? '').join('')
      const reasoning = blocks.filter((b) => b.type === 'reasoning').map((b) => b.text ?? '').join('')
      if (text || reasoning) {
        bridge.emitEvent({
          type: 'assistant_message',
          text,
          ...(reasoning ? { reasoning } : {}),
        })
      }
    } else if (event.type === 'turn/end') {
      const data = event.data as { reason?: { kind?: string; error?: { message?: string } } }
      if (data.reason?.kind === 'error') {
        bridge.emitEvent({
          type: 'error',
          message: data.reason.error?.message || 'Agent turn failed',
        })
      }
    }
  })

  async function ensureAgent(): Promise<Agent> {
    if (activeAgent) return activeAgent
    sessionCounter += 1
    const id = SessionId(`freemusic-${Date.now()}-${sessionCounter}`)
    activeAgent = await ctx.agentLoop.create(id, {
      provider: 'deepseek',
      model: currentModel,
    })
    return activeAgent
  }

  await ensureAgent()

  const controller: FreeMusicRuntimeController = {
    bridge,
    ctx,
    async configure(patch) {
      adapter.updateConfig({
        ...(patch.baseURL ? { baseURL: patch.baseURL } : {}),
        ...(patch.apiKey !== undefined ? { apiKey: patch.apiKey } : {}),
        ...(patch.model ? { defaultModel: patch.model } : {}),
      })
      if (patch.model && patch.model !== currentModel) {
        currentModel = patch.model
        await controller.resetSession()
      }
    },
    hydrateContext(payload) {
      if (Array.isArray(payload.memories)) {
        savedMemories = payload.memories.filter((m): m is string => typeof m === 'string' && m.trim().length > 0)
      }
      if (Array.isArray(payload.recentTurns)) {
        pendingPriorTurns = payload.recentTurns.slice(-16)
      }
    },
    async sendMessage(text, deviceContext) {
      const agent = await ensureAgent()
      let fullText = text.trim()
      if (!fullText) return

      const extraSections: string[] = []

      // On the first turn after app restart, attach recent persisted chat turns so DSH keeps continuity
      if (pendingPriorTurns.length > 0) {
        const transcript = pendingPriorTurns
          .map((t) => `${t.role === 'user' ? '用户' : 'DSH'}：${t.text.slice(0, 300)}`)
          .join('\n')
        extraSections.push(`<prior_conversation>\n以下是 App 重启前的最近对话记录（供延续上下文参考）：\n${transcript}\n</prior_conversation>`)
        pendingPriorTurns = []
      }

      const activeMemories = (deviceContext?.userMemories && deviceContext.userMemories.length > 0)
        ? deviceContext.userMemories
        : savedMemories
      if (activeMemories.length > 0) {
        extraSections.push(`<user_memory>\n${activeMemories.map((m) => `- ${m}`).join('\n')}\n</user_memory>`)
      }

      if (deviceContext) {
        const lines: string[] = []
        if (deviceContext.nowPlaying) {
          const np = deviceContext.nowPlaying
          lines.push(`当前播放：${np.title} - ${np.artist} [${np.videoId}] (${np.isPlaying ? '播放中' : '已暂停'})`)
        } else {
          lines.push('当前播放：无')
        }
        if (deviceContext.playbackMode) {
          lines.push(`播放模式：${deviceContext.playbackMode}`)
        }
        if (deviceContext.sleepTimer) {
          lines.push(`睡眠定时：${deviceContext.sleepTimer}`)
        }
        if (typeof deviceContext.localTrackCount === 'number') {
          lines.push(`本地离线曲库总数：${deviceContext.localTrackCount} 首`)
        }
        if (deviceContext.playlists && deviceContext.playlists.length > 0) {
          lines.push(`本地歌单：${deviceContext.playlists.map((p) => `${p.name}(${p.count}首)`).join('、')}`)
        }
        if (deviceContext.recentTracks && deviceContext.recentTracks.length > 0) {
          const sample = deviceContext.recentTracks
            .slice(0, 15)
            .map((t) => `${t.title}-${t.artist}[${t.videoId}]`)
            .join('、')
          lines.push(`近期本地曲目：${sample}`)
        }
        extraSections.push(`<device_context>\n${lines.join('\n')}\n</device_context>`)
      }

      if (extraSections.length > 0) {
        fullText = `${fullText}\n\n${extraSections.join('\n\n')}`
      }

      agent.followup(createUserMessage({
        content: [{ type: 'text', text: fullText }],
        source: { kind: 'user' },
      }))
    },
    cancel() {
      activeAgent?.cancel({ kind: 'user' })
    },
    async resetSession() {
      pendingPriorTurns = []
      if (activeAgent) {
        activeAgent.cancel({ kind: 'user' })
        await activeAgent.whenIdle().catch(() => {})
        activeAgent = null
      }
      await ensureAgent()
    },
    async whenIdle() {
      if (activeAgent) {
        await activeAgent.whenIdle()
      }
    },
    async dispose() {
      if (activeAgent) {
        activeAgent.cancel({ kind: 'user' })
        await activeAgent.whenIdle().catch(() => {})
        activeAgent = null
      }
      await ctx.fiber.dispose()
    },
    resolveTool: (id, json) => bridge.resolveTool(id, json),
    rejectTool: (id, msg) => bridge.rejectTool(id, msg),
    onFetchHead: (id, status) => bridge.onFetchHead(id, status),
    onFetchChunk: (id, chunk) => bridge.onFetchChunk(id, chunk),
    onFetchEnd: (id, err) => bridge.onFetchEnd(id, err),
  }

  bridge.emitEvent({ type: 'ready', version: '0.1.0-dsh' })
  return controller
}

// Auto-bootstrap when loaded inside iOS WKWebView
if (typeof window !== 'undefined' && typeof document !== 'undefined') {
  createFreeMusicRuntime()
    .then((runtime) => {
      window.FreeMusicDSH = runtime
    })
    .catch((err) => {
      const msg = err instanceof Error ? err.message : String(err)
      window.webkit?.messageHandlers?.freeMusic?.postMessage({
        type: 'event',
        event: { type: 'error', message: `DSH bootstrap failed: ${msg}` },
      })
    })
}
